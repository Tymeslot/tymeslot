defmodule TymeslotWeb.StripeWebhookPayloadVersionTest do
  @moduledoc """
  The Connect endpoint reads events in the shape Stripe sends them.

  An endpoint renders its events at the API version it was created with,
  whatever version the client library pins. Each test here signs a body of an
  older version (`2020-08-27`), posts it to the real endpoint and lets the
  real signature check decode it, so a field the newer version dropped or
  moved still reaches the handler that reads it.
  """

  use TymeslotWeb.ConnCase, async: true

  @moduletag :payments
  @moduletag :webhooks
  @moduletag :controllers
  @moduletag :integration

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Repo
  alias Tymeslot.StripeWebhookFixtures

  @connect_secret "whsec_connect_2020"

  defp post_signed(conn, path, body, signature) do
    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("stripe-signature", signature)
    |> post(path, body)
  end

  describe "Connect endpoint" do
    setup do
      with_scoped_config(:tymeslot, stripe_connect_webhook_secret: @connect_secret)

      :ok
    end

    test "a dispute before the charge id is known finds the booking by its payment intent",
         %{conn: conn} do
      payment =
        insert(:booking_payment,
          stripe_account_id: "acct_fixtureHost",
          stripe_payment_intent_id: "pi_1SfixtureBookingIntent",
          stripe_charge_id: nil,
          status: :paid
        )

      body = StripeWebhookFixtures.body("charge.dispute.created")
      signature = StripeWebhookFixtures.signature(body, @connect_secret)

      assert conn |> post_signed("/webhooks/stripe/connect", body, signature) |> response(200) ==
               ""

      reloaded = Repo.reload!(payment)
      assert reloaded.status == :disputed
      assert reloaded.last_event_id == "evt_1SfixtureDisputeCreated"
    end

    test "a body altered after signing is still rejected", %{conn: conn} do
      payment =
        insert(:booking_payment,
          stripe_account_id: "acct_fixtureHost",
          stripe_payment_intent_id: "pi_1SfixtureBookingIntent",
          status: :paid
        )

      body = StripeWebhookFixtures.body("charge.dispute.created")
      signature = StripeWebhookFixtures.signature(body, @connect_secret)
      tampered = String.replace(body, "fraudulent", "duplicate")

      assert conn
             |> post_signed("/webhooks/stripe/connect", tampered, signature)
             |> response(400) == ""

      assert Repo.reload!(payment).status == :paid
    end
  end
end
