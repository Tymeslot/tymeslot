defmodule TymeslotWeb.StripeConnectWebhookTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :payments
  @moduletag :controllers

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Payments.Webhooks.IdempotencyCache
  alias Tymeslot.Payments.Webhooks.StripeEventQueries
  alias Tymeslot.PaymentTestHelpers
  alias Tymeslot.Repo
  alias Tymeslot.StripeFixtures
  alias Tymeslot.StripeStub
  alias Tymeslot.StripeWebhookFixtures

  @secret "whsec_test_connect"

  setup do
    with_scoped_config(:tymeslot, :stripe_connect_webhook_secret, @secret)
  end

  defp post_connect(conn, payload, signature \\ nil) do
    signature = signature || PaymentTestHelpers.generate_stripe_signature(payload, @secret)

    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("stripe-signature", signature)
    |> assign(:raw_body, payload)
    |> post("/webhooks/stripe/connect", payload)
  end

  describe "POST /webhooks/stripe/connect" do
    test "returns an empty 400 when signature verification fails", %{conn: conn} do
      payload = ~s({"id":"evt_BAD","type":"account.updated"})

      assert conn |> post_connect(payload, "t=1,v1=BAD") |> response(400) == ""
    end

    test "acknowledges and records a signed but malformed event, so Stripe stops redelivering it",
         %{conn: conn} do
      # `account.updated` without a `data.object` is rejected by its handler
      # as `:invalid_event`, which no retry can fix.
      event_id = unique_event_id("evt_MALFORMED")
      payload = Jason.encode!(%{"id" => event_id, "type" => "account.updated"})

      assert conn |> post_connect(payload) |> response(200) == ""
      assert IdempotencyCache.reserve(event_id) == {:ok, :already_processed}
    end

    test "returns 200 and records the event when it is dispatched to a known handler",
         %{conn: conn} do
      now = System.os_time(:second)
      event_id = unique_event_id("evt_OK")

      payload =
        Jason.encode!(%{
          "id" => event_id,
          "type" => "account.updated",
          "created" => now,
          "data" => %{"object" => %{"id" => "acct_UNKNOWN", "created" => now}}
        })

      assert conn |> post_connect(payload) |> response(200) == ""

      assert StripeEventQueries.get_by_stripe_id(event_id).event_type ==
               "account.updated"
    end

    test "answers 503 when the account update fails, so Stripe redelivers the event",
         %{conn: conn} do
      now = System.os_time(:second)
      account = insert(:connect_account, charges_enabled: false, last_account_event_at: nil)
      event_id = unique_event_id("evt_REJECTED")

      payload =
        Jason.encode!(%{
          "id" => event_id,
          "type" => "account.updated",
          "created" => now,
          "data" => %{
            "object" => %{
              "id" => account.provider_account_id,
              "created" => now,
              "charges_enabled" => "not-a-boolean"
            }
          }
        })

      assert conn |> post_connect(payload) |> response(503) == ""
      refute StripeEventQueries.get_by_stripe_id(event_id)
    end

    test "returns 200 when event type has no registered handler (silently ignored)",
         %{conn: conn} do
      event_id = unique_event_id("evt_PING")
      payload = Jason.encode!(%{"id" => event_id, "type" => "ping.event"})

      assert conn |> post_connect(payload) |> response(200) == ""
    end

    test "a replayed event is acknowledged without being applied again", %{conn: conn} do
      now = System.os_time(:second)
      account = insert(:connect_account, charges_enabled: false, last_account_event_at: nil)

      payload =
        Jason.encode!(%{
          "id" => unique_event_id("evt_DUPLICATE"),
          "type" => "account.updated",
          "created" => now,
          "data" => %{
            "object" => %{
              "id" => account.provider_account_id,
              "created" => now,
              "charges_enabled" => true,
              "payouts_enabled" => true,
              "details_submitted" => true
            }
          }
        })

      assert conn |> post_connect(payload) |> response(200) == ""
      applied = Repo.reload!(account)
      assert applied.charges_enabled

      # Put the row back as it was, its ordering guard included, so that a
      # second dispatch of the same event would show.
      applied
      |> Changeset.change(charges_enabled: false, last_account_event_at: nil)
      |> Repo.update!()

      assert build_conn() |> post_connect(payload) |> response(200) == ""
      refute Repo.reload!(account).charges_enabled
    end

    test "a failed-signature attempt never reserves the event, so a genuine delivery is dispatched",
         %{conn: conn} do
      now = System.os_time(:second)
      event_id = unique_event_id("evt_REDELIVERY")

      payload =
        Jason.encode!(%{
          "id" => event_id,
          "type" => "account.updated",
          "created" => now,
          "data" => %{"object" => %{"id" => "acct_UNKNOWN", "created" => now}}
        })

      assert conn |> post_connect(payload, "t=1,v1=BAD") |> response(400) == ""

      # A forged payload carrying a guessed event id must not claim the dedup
      # slot, or Stripe's genuine delivery would be swallowed as a duplicate
      # and never recorded as processed below.
      refute StripeEventQueries.get_by_stripe_id(event_id)

      assert build_conn() |> post_connect(payload) |> response(200) == ""
      assert IdempotencyCache.reserve(event_id) == {:ok, :already_processed}
    end

    test "returns an empty 503 when the webhook secret is not configured (so Stripe retries)", %{
      conn: conn
    } do
      without_scoped_config(:tymeslot, :stripe_connect_webhook_secret)

      payload = ~s({"id":"evt_X","type":"account.updated"})

      assert conn |> post_connect(payload, "t=1,v1=X") |> response(503) == ""
    end
  end

  describe "charge.refunded found only through Stripe" do
    test "a Stripe blip answers 503, and the redelivery records the refund" do
      meeting = insert(:meeting)

      bp =
        insert(:booking_payment,
          meeting: meeting,
          provider_account_id: "acct_BLIP_HOST",
          status: :paid,
          amount_cents: 5000,
          refunded_amount_cents: 0,
          provider_charge_id: nil,
          provider_payment_id: nil
        )

      payload =
        StripeWebhookFixtures.connect_event(
          "charge.refunded",
          %{
            "id" => "ch_BLIP",
            "object" => "charge",
            "payment_intent" => "pi_BLIP",
            "amount_refunded" => 5000
          },
          "acct_BLIP_HOST"
        )

      StripeStub.stub(:retrieve_payment_intent, {:transport_error, :timeout})
      StripeStub.stub(:list_refunds, StripeFixtures.list([]))

      assert build_conn() |> post_connect(payload) |> response(503) == ""
      assert Repo.reload!(bp).refunded_amount_cents == 0

      StripeStub.stub(
        :retrieve_payment_intent,
        StripeFixtures.object("payment_intent_with_latest_charge", %{
          "id" => "pi_BLIP",
          "metadata" => %{"meeting_id" => meeting.id}
        })
      )

      assert build_conn() |> post_connect(payload) |> response(200) == ""

      reloaded = Repo.reload!(bp)
      assert reloaded.refunded_amount_cents == 5000
      assert reloaded.status == :refunded
    end
  end

  describe "account.application.deauthorized" do
    setup do
      with_scoped_config(:tymeslot,
        feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
        meeting_payments_enabled: true
      )
    end

    test "a host removing Tymeslot at Stripe stops being offered paid types", %{conn: conn} do
      user = insert(:user)
      insert(:profile, user: user)

      account =
        insert(:connect_account,
          user: user,
          charges_enabled: true,
          oauth_connected_at: ~U[2026-01-01 00:00:00Z]
        )

      paid = insert(:meeting_type, user: user, payment_required: true, price_cents: 5000)
      free = insert(:meeting_type, user: user, name: "Free intro")

      offered = fn ->
        user.id |> MeetingTypes.get_public_meeting_types() |> Enum.map(& &1.id)
      end

      assert paid.id in offered.()

      payload =
        Jason.encode!(%{
          "id" => unique_event_id("evt_DEAUTH"),
          "type" => "account.application.deauthorized",
          "created" => System.os_time(:second),
          "account" => account.provider_account_id,
          "data" => %{
            "object" => %{"id" => "ca_PLATFORM", "object" => "application", "name" => "Tymeslot"}
          }
        })

      assert conn |> post_connect(payload) |> response(200) == ""

      assert offered.() == [free.id]
    end
  end

  # The idempotency cache's in-memory tier outlives the sandbox, so every
  # test delivers an event id no other test has used.
  defp unique_event_id(prefix), do: "#{prefix}_#{System.unique_integer([:positive])}"
end
