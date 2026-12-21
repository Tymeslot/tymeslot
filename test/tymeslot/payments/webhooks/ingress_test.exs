defmodule Tymeslot.Payments.Webhooks.IngressTest do
  # async: false: ErrorTracker's switch is global application env, and so is the
  # Logger level one test lowers.
  use Tymeslot.DataCase, async: false

  @moduletag :payments
  @moduletag :webhooks
  @moduletag sync: [:app_env, :logger]

  import ExUnit.CaptureLog
  import Tymeslot.AdminAlertsCaptureHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias ErrorTracker.Error
  alias Tymeslot.MeetingPayments.ConnectAccountQueries
  alias Tymeslot.MeetingPayments.ConnectAccountSchema
  alias Tymeslot.Payments.Webhooks.IdempotencyCache
  alias Tymeslot.Payments.Webhooks.Ingress
  alias Tymeslot.Payments.Webhooks.StripeEventQueries
  alias Tymeslot.PaymentTestHelpers
  alias Tymeslot.Test.LogCapture

  @platform_secret "whsec_ingress_platform"
  @connect_secret "whsec_ingress_connect"

  # The handlers run in the process that delivers the event: the test's own.
  defmodule RecordingHandler do
    @behaviour Tymeslot.Payments.Behaviours.WebhookHandler

    alias Tymeslot.Payments.Behaviours.WebhookHandler

    @impl WebhookHandler
    def handle(%{"data" => %{"object" => object}}) do
      send(self(), {:handled, object})
      {:ok, %{}}
    end
  end

  defmodule TimingOutHandler do
    @behaviour Tymeslot.Payments.Behaviours.WebhookHandler

    alias Tymeslot.Payments.Behaviours.WebhookHandler

    @impl WebhookHandler
    def handle(_event), do: {:error, :retry_later, :database_timeout}
  end

  defmodule RefusingHandler do
    @behaviour Tymeslot.Payments.Behaviours.WebhookHandler

    alias Tymeslot.Payments.Behaviours.WebhookHandler

    @impl WebhookHandler
    def handle(_event), do: {:error, :permanent, :unusable}
  end

  defmodule BrokenHandler do
    @behaviour Tymeslot.Payments.Behaviours.WebhookHandler

    alias Tymeslot.Payments.Behaviours.WebhookHandler

    @impl WebhookHandler
    def handle(_event), do: raise("a bug for cus_secret")
  end

  defmodule ExitingHandler do
    @behaviour Tymeslot.Payments.Behaviours.WebhookHandler

    alias Tymeslot.Payments.Behaviours.WebhookHandler

    @impl WebhookHandler
    def handle(_event), do: exit({:timeout, {GenServer, :call, [:cus_secret]}})
  end

  defmodule ThrowingHandler do
    @behaviour Tymeslot.Payments.Behaviours.WebhookHandler

    alias Tymeslot.Payments.Behaviours.WebhookHandler

    @impl WebhookHandler
    def handle(_event), do: throw(:cus_secret)
  end

  # Knows one event type, whose handler each test may choose, and ignores
  # another.
  defmodule PlatformRegistry do
    @behaviour Tymeslot.Payments.Behaviours.WebhookRegistry

    alias Tymeslot.AppEnv
    alias Tymeslot.Payments.Behaviours.WebhookRegistry

    @impl WebhookRegistry
    def handler_for("checkout.session.completed"),
      do: AppEnv.fetch_env!(:tymeslot, :ingress_test_handler)

    def handler_for("application_fee.created"), do: :ignore
    def handler_for(_event_type), do: nil
  end

  setup :capture_scoped_admin_alerts

  setup do
    with_scoped_config(:tymeslot,
      stripe_webhook_secret: @platform_secret,
      stripe_connect_webhook_secret: @connect_secret,
      platform_webhook_registry: PlatformRegistry,
      ingress_test_handler: RecordingHandler
    )
  end

  defp deliver(endpoint, event, secret \\ nil) do
    body = Jason.encode!(event)
    secret = secret || if endpoint == :platform, do: @platform_secret, else: @connect_secret
    Ingress.process(endpoint, body, PaymentTestHelpers.generate_stripe_signature(body, secret))
  end

  defp event(type, object, extra \\ %{}) do
    Map.merge(
      %{
        "id" => "evt_#{System.unique_integer([:positive])}",
        "type" => type,
        "created" => 1_700_000_000,
        "livemode" => false,
        "data" => %{"object" => object}
      },
      extra
    )
  end

  defp checkout_completed,
    do: event("checkout.session.completed", %{"id" => "cs_ingress", "mode" => "subscription"})

  describe "verification" do
    test "an endpoint without a signing secret is not configured" do
      with_scoped_config(:tymeslot, stripe_connect_webhook_secret: "")

      capture_log(fn ->
        assert {:error, :not_configured} =
                 deliver(:connect, event("account.updated", %{"id" => "acct_1"}))
      end)
    end

    test "a payload signed with another endpoint's secret is rejected" do
      capture_log(fn ->
        assert {:error, :invalid_signature} =
                 deliver(:platform, checkout_completed(), @connect_secret)
      end)

      refute_received {:handled, _session}
    end

    test "a body altered after signing is rejected" do
      body = Jason.encode!(checkout_completed())
      signature = PaymentTestHelpers.generate_stripe_signature(body, @platform_secret)
      tampered = String.replace(body, "cs_ingress", "cs_forged")

      capture_log(fn ->
        assert {:error, :invalid_signature} = Ingress.process(:platform, tampered, signature)
        assert {:error, :invalid_signature} = Ingress.process(:platform, body, nil)
      end)

      refute_received {:handled, _session}
    end

    test "a correctly signed body that is not a JSON object is an invalid payload" do
      for body <- ["not json", ~s(["evt_in_a_list"])] do
        signature = PaymentTestHelpers.generate_stripe_signature(body, @platform_secret)

        capture_log(fn ->
          assert {:error, :invalid_payload} = Ingress.process(:platform, body, signature)
        end)
      end
    end

    test "a verified event without an id is an invalid payload" do
      capture_log(fn ->
        assert {:error, :invalid_payload} =
                 deliver(:platform, Map.delete(checkout_completed(), "id"))
      end)
    end
  end

  describe "dispatch" do
    test "a verified event reaches its handler once, and a redelivery is a duplicate" do
      event = checkout_completed()

      assert {:ok, :processed} = deliver(:platform, event)
      assert_received {:handled, %{"id" => "cs_ingress"}}

      assert {:ok, :duplicate} = deliver(:platform, event)
      refute_received {:handled, _session}
    end

    test "a handler's retryable failure releases the event, so the redelivery runs again" do
      with_scoped_config(:tymeslot, ingress_test_handler: TimingOutHandler)
      event = checkout_completed()

      capture_log(fn -> assert {:error, :retry_later} = deliver(:platform, event) end)

      with_scoped_config(:tymeslot, ingress_test_handler: RecordingHandler)
      assert {:ok, :processed} = deliver(:platform, event)
      assert_received {:handled, _session}
    end

    test "a handler's permanent failure is acknowledged, so a redelivery is not run" do
      with_scoped_config(:tymeslot, ingress_test_handler: RefusingHandler)
      event = checkout_completed()

      capture_log(fn -> assert {:error, :permanent} = deliver(:platform, event) end)
      assert {:ok, :duplicate} = deliver(:platform, event)
    end

    test "an event without an object is a permanent failure" do
      event = put_in(checkout_completed(), ["data"], %{})

      capture_log(fn -> assert {:error, :permanent} = deliver(:platform, event) end)
      refute_received {:handled, _session}
    end

    test "a handler that raises is retried, and recorded with its event by exception module" do
      with_config(:error_tracker, enabled: true)
      with_scoped_config(:tymeslot, ingress_test_handler: BrokenHandler)
      event = checkout_completed()

      capture_log(fn ->
        assert {:error, :retry_later} = deliver(:platform, event)
        assert {:error, :retry_later} = deliver(:platform, event)
      end)

      # Both attempts raised from the same site, so they are one error.
      assert [%Error{reason: "{:raised, RuntimeError}"} = error] =
               Error |> Repo.all() |> Repo.preload(:occurrences)

      assert [%{context: context} = occurrence, _second] = error.occurrences
      refute inspect(occurrence) =~ "cus_secret"
      assert context["event_id"] == event["id"]
      assert context["event_type"] == "checkout.session.completed"
    end

    test "a handler that exits or throws is retried and recorded, and the redelivery runs" do
      with_config(:error_tracker, enabled: true)

      for {handler, reason} <- [{ExitingHandler, ":exited"}, {ThrowingHandler, ":threw"}] do
        with_scoped_config(:tymeslot, ingress_test_handler: handler)
        event = checkout_completed()

        capture_log(fn -> assert {:error, :retry_later} = deliver(:platform, event) end)

        # Recorded under the event, by kind of failure, without the value it
        # carried (an exit or throw value can quote the Stripe object).
        assert [occurrence] =
                 Error
                 |> Repo.all()
                 |> Repo.preload(:occurrences)
                 |> Enum.flat_map(& &1.occurrences)
                 |> Enum.filter(&(&1.context["event_id"] == event["id"]))

        assert occurrence.context["error.reason"] == reason
        refute inspect(occurrence) =~ "cus_secret"

        with_scoped_config(:tymeslot, ingress_test_handler: RecordingHandler)
        assert {:ok, :processed} = deliver(:platform, event)
        assert_received {:handled, _session}
      end
    end

    test "the platform endpoint keeps the processed event's payload; Connect does not" do
      platform = checkout_completed()
      connect = event("charge.succeeded", %{"id" => "ch_connect"}, %{"account" => "acct_1"})

      assert {:ok, :processed} = deliver(:platform, platform)

      capture_log(fn -> assert {:ok, :processed} = deliver(:connect, connect) end)

      assert %{payload: %{"id" => id}} =
               StripeEventQueries.get_by_stripe_id(platform["id"])

      assert id == platform["id"]
      assert %{payload: nil} = StripeEventQueries.get_by_stripe_id(connect["id"])
    end
  end

  describe "Connect events" do
    @enabled_account %{
      "charges_enabled" => true,
      "payouts_enabled" => true,
      "details_submitted" => true
    }

    defp account_event(account, object_extra, event_extra) do
      event(
        "account.updated",
        Map.merge(%{"id" => account.provider_account_id}, object_extra),
        event_extra
      )
    end

    defp connect_account do
      insert(:connect_account,
        charges_enabled: false,
        payouts_enabled: false,
        details_submitted: false,
        disabled_reason: nil,
        last_account_event_at: nil
      )
    end

    test "an event reaches its handler and updates the connected account" do
      account = connect_account()
      now = System.os_time(:second)

      event =
        account_event(
          account,
          %{
            "charges_enabled" => true,
            "payouts_enabled" => true,
            "details_submitted" => true,
            "requirements" => %{"disabled_reason" => "requirements.past_due"}
          },
          %{"created" => now}
        )

      assert {:ok, :processed} = deliver(:connect, event)

      reloaded = Repo.get!(ConnectAccountSchema, account.id)
      assert reloaded.charges_enabled
      assert reloaded.payouts_enabled
      assert reloaded.details_submitted
      assert reloaded.disabled_reason == "requirements.past_due"
      assert DateTime.to_unix(reloaded.last_account_event_at) == now
    end

    # Stripe retries a failed delivery for up to 72 hours, always carrying the
    # original `created`; an age check would drop an event whose first delivery
    # failed transiently. Replay protection is the signature's timestamp
    # tolerance.
    test "an event older than five minutes is still processed" do
      account = connect_account()
      old = System.os_time(:second) - 6 * 60

      event = account_event(account, @enabled_account, %{"created" => old})

      assert {:ok, :processed} = deliver(:connect, event)
      assert Repo.get!(ConnectAccountSchema, account.id).charges_enabled
    end

    test "an event without a created timestamp is dispatched, ordered as the oldest" do
      account = connect_account()

      event =
        account
        |> account_event(@enabled_account, %{})
        |> Map.delete("created")

      assert {:ok, :processed} = deliver(:connect, event)

      reloaded = Repo.get!(ConnectAccountSchema, account.id)
      assert reloaded.charges_enabled
      assert DateTime.to_unix(reloaded.last_account_event_at) == 0
    end

    # Events of the other mode: see the Connect source in `Ingress`.
    defp live_connection do
      user = insert(:user)
      insert(:profile, user: user)

      insert(:connect_account,
        user: user,
        charges_enabled: true,
        payouts_enabled: true,
        details_submitted: true,
        oauth_connected_at: ~U[2026-01-01 00:00:00Z],
        last_account_event_at: nil
      )
    end

    defp restricting_update(account, livemode) do
      account_event(
        account,
        %{"charges_enabled" => false, "payouts_enabled" => false, "details_submitted" => true},
        %{"created" => System.os_time(:second), "livemode" => livemode}
      )
    end

    test "a test-mode account update on live keys leaves a live connection alone" do
      with_scoped_config(:tymeslot, stripe_secret_key: "sk_live_platform")
      account = live_connection()

      assert {:ok, :processed} = deliver(:connect, restricting_update(account, false))

      reloaded = Repo.get!(ConnectAccountSchema, account.id)
      assert reloaded.charges_enabled
      assert reloaded.payouts_enabled
      assert is_nil(reloaded.last_account_event_at)
    end

    test "a live-mode account update on live keys applies" do
      with_scoped_config(:tymeslot, stripe_secret_key: "sk_live_platform")
      account = live_connection()

      assert {:ok, :processed} = deliver(:connect, restricting_update(account, true))

      refute Repo.get!(ConnectAccountSchema, account.id).charges_enabled
    end

    test "a live-mode account update on test keys leaves the connection alone" do
      with_scoped_config(:tymeslot, stripe_secret_key: "sk_test_platform")
      account = live_connection()

      assert {:ok, :processed} = deliver(:connect, restricting_update(account, true))

      assert Repo.get!(ConnectAccountSchema, account.id).charges_enabled
    end

    test "an event without a boolean livemode is handled as any other" do
      with_scoped_config(:tymeslot, stripe_secret_key: "sk_live_platform")
      account = live_connection()
      event = account |> restricting_update(false) |> Map.delete("livemode")

      assert {:ok, :processed} = deliver(:connect, event)

      refute Repo.get!(ConnectAccountSchema, account.id).charges_enabled
    end

    test "a test-mode deauthorisation on live keys leaves a live connection alone" do
      with_scoped_config(:tymeslot, stripe_secret_key: "sk_live_platform")
      account = live_connection()

      event =
        event(
          "account.application.deauthorized",
          %{"id" => "ca_PLATFORM", "object" => "application"},
          %{
            "account" => account.provider_account_id,
            "created" => System.os_time(:second),
            "livemode" => false
          }
        )

      assert {:ok, :processed} = deliver(:connect, event)

      assert ConnectAccountQueries.live_for_user(account.user_id)
    end

    test "a test-mode deauthorisation on test keys still disconnects" do
      with_scoped_config(:tymeslot, stripe_secret_key: "sk_test_platform")
      account = live_connection()

      event =
        event(
          "account.application.deauthorized",
          %{"id" => "ca_PLATFORM", "object" => "application"},
          %{
            "account" => account.provider_account_id,
            "created" => System.os_time(:second),
            "livemode" => false
          }
        )

      assert {:ok, :processed} = deliver(:connect, event)

      refute ConnectAccountQueries.live_for_user(account.user_id)
    end

    test "the platform endpoint does not filter by mode" do
      with_scoped_config(:tymeslot, stripe_secret_key: "sk_live_platform")

      assert {:ok, :processed} = deliver(:platform, checkout_completed())

      assert_received {:handled, %{"id" => "cs_ingress"}}
    end

    test "a failed account update is retried rather than acknowledged" do
      account = connect_account()

      event =
        account_event(account, %{"charges_enabled" => "not-a-boolean"}, %{
          "created" => System.os_time(:second)
        })

      capture_log(fn -> assert {:error, :retry_later} = deliver(:connect, event) end)

      # Released, so Stripe's redelivery is taken up again.
      assert IdempotencyCache.reserve(event["id"]) == {:ok, :reserved}
      refute Repo.get!(ConnectAccountSchema, account.id).charges_enabled
    end

    test "a handler's :invalid_event is a permanent failure, so Stripe stops redelivering" do
      event = event("account.updated", %{})

      capture_log(fn -> assert {:error, :permanent} = deliver(:connect, event) end)
      assert IdempotencyCache.reserve(event["id"]) == {:ok, :already_processed}
    end
  end

  describe "a deployment without a platform registry" do
    setup do
      with_scoped_config(:tymeslot, platform_webhook_registry: nil)
    end

    test "has no platform endpoint, so a correctly signed delivery is not configured" do
      event = checkout_completed()

      refute Ingress.platform_endpoint?()
      capture_log(fn -> assert {:error, :not_configured} = deliver(:platform, event) end)

      refute_received {:handled, _object}
      # Never reserved, so nothing would hold back the event's redelivery.
      assert IdempotencyCache.reserve(event["id"]) == {:ok, :reserved}
    end

    test "still processes Connect events" do
      account = connect_account()

      assert {:ok, :processed} = deliver(:connect, account_event(account, @enabled_account, %{}))
      assert Repo.get!(ConnectAccountSchema, account.id).charges_enabled
    end
  end

  test "the platform endpoint exists once a registry is configured" do
    assert Ingress.platform_endpoint?()
  end

  describe "event types without a handler" do
    test "an unknown platform type is logged without the object's details and acknowledged" do
      object = %{
        "id" => "obj_123",
        "object" => "charge",
        "metadata" => %{"email" => "sensitive@example.com"}
      }

      event = event("charge.unknown", object)

      events =
        LogCapture.with_capture([scope: :test, logger_level: :info], fn ->
          assert {:ok, :processed} = deliver(:platform, event)
          LogCapture.drain()
        end)

      assert [logged] =
               Enum.filter(
                 events,
                 &(LogCapture.message_text(&1.msg) == "Ignoring unhandled Stripe webhook event")
               )

      assert LogCapture.user_metadata(logged).event_type == "charge.unknown"
      refute inspect(events) =~ "sensitive"

      refute_received {:handled, _object}
      refute_received {:send_alert, _type, _payload}
      assert {:ok, :duplicate} = deliver(:platform, event)
    end

    test "a deliberately ignored platform type is acknowledged without a handler or an alert" do
      event = event("application_fee.created", %{"id" => "fee_1"})

      assert {:ok, :processed} = deliver(:platform, event)

      refute_received {:handled, _object}
      refute_received {:send_alert, _type, _payload}
      assert {:ok, :duplicate} = deliver(:platform, event)
    end

    test "the Connect endpoint acknowledges an unregistered type without an alert" do
      capture_log(fn ->
        assert {:ok, :processed} = deliver(:connect, event("charge.succeeded", %{"id" => "ch_1"}))
      end)

      refute_received {:send_alert, _type, _payload}
    end
  end
end
