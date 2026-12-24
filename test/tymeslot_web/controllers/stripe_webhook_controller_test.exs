defmodule TymeslotWeb.StripeWebhookControllerTest do
  @moduledoc """
  Which Stripe endpoints Core serves, and the status each outcome of a
  delivery is answered with.

  The router serves `/webhooks/stripe` only where a platform registry was
  configured at compile time, which Core by itself does not do, so the platform
  action is called directly. The Connect events themselves are covered by
  `TymeslotWeb.StripeConnectWebhookTest`.
  """

  use TymeslotWeb.ConnCase, async: true

  @moduletag :payments
  @moduletag :webhooks
  @moduletag :controllers

  import Ecto.Query, only: [from: 2]
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Payments.Webhooks.IdempotencyCache
  alias Tymeslot.Payments.Webhooks.StripeEventSchema, as: WebhookEvent
  alias Tymeslot.PaymentTestHelpers
  alias Tymeslot.Repo
  alias TymeslotWeb.Router
  alias TymeslotWeb.StripeWebhookController

  @platform_secret "whsec_controller_platform"
  @connect_secret "whsec_controller_connect"

  defmodule AcceptingHandler do
    @behaviour Tymeslot.Payments.Behaviours.WebhookHandler

    alias Tymeslot.Payments.Behaviours.WebhookHandler

    @impl WebhookHandler
    def handle(%{"id" => id}) do
      send(self(), {:handled, id})
      :ok
    end
  end

  defmodule PlatformRegistry do
    @behaviour Tymeslot.Payments.Behaviours.WebhookRegistry

    alias Tymeslot.Payments.Behaviours.WebhookRegistry

    @impl WebhookRegistry
    def handler_for(_event_type), do: AcceptingHandler
  end

  setup do
    with_scoped_config(:tymeslot,
      stripe_webhook_secret: @platform_secret,
      stripe_connect_webhook_secret: @connect_secret
    )
  end

  defp signed(conn, payload, secret) do
    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header(
      "stripe-signature",
      PaymentTestHelpers.generate_stripe_signature(payload, secret)
    )
  end

  defp account_updated(object \\ %{"id" => "acct_UNKNOWN"}),
    do: PaymentTestHelpers.mock_stripe_webhook_event("account.updated", object)

  describe "the endpoints Core serves" do
    test "there is no platform endpoint: a correctly signed delivery is a 404", %{conn: conn} do
      # A registry and a secret are in place, so only the missing route can
      # turn the delivery away.
      with_scoped_config(:tymeslot, platform_webhook_registry: PlatformRegistry)

      event = account_updated()
      payload = Jason.encode!(event)

      conn = conn |> signed(payload, @platform_secret) |> post("/webhooks/stripe", payload)

      assert response(conn, 404)

      refute_received {:handled, _event_id}
    end

    test "the only Stripe webhook route is the Connect one" do
      stripe_routes =
        for %{path: "/webhooks/stripe" <> _rest} = route <- Router.__routes__(),
            do: {route.verb, route.path}

      assert stripe_routes == [{:post, "/webhooks/stripe/connect"}]
    end
  end

  describe "the platform action" do
    test "answers an empty 200 once the registry's handler has run", %{conn: conn} do
      with_scoped_config(:tymeslot, platform_webhook_registry: PlatformRegistry)

      %{"id" => event_id} = event = account_updated()
      payload = Jason.encode!(event)

      conn =
        conn
        |> signed(payload, @platform_secret)
        |> assign(:raw_body, payload)
        |> StripeWebhookController.webhook(%{})

      assert response(conn, 200) == ""
      assert_received {:handled, ^event_id}
    end

    test "answers an empty 503 without a registry", %{conn: conn} do
      payload = Jason.encode!(account_updated())

      conn =
        conn
        |> signed(payload, @platform_secret)
        |> assign(:raw_body, payload)
        |> StripeWebhookController.webhook(%{})

      assert response(conn, 503) == ""
    end
  end

  describe "POST /webhooks/stripe/connect" do
    test "returns an empty 400 when the signature is missing", %{conn: conn} do
      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/webhooks/stripe/connect", Jason.encode!(account_updated()))

      assert response(conn, 400) == ""
    end

    test "returns an empty 400 when the signature header is malformed", %{conn: conn} do
      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> put_req_header("stripe-signature", "invalid_signature")
        |> post("/webhooks/stripe/connect", Jason.encode!(account_updated()))

      assert response(conn, 400) == ""
    end

    test "returns an empty 400 when the signature is for a different payload", %{conn: conn} do
      signed_payload = Jason.encode!(account_updated())
      sent_payload = Jason.encode!(account_updated())

      conn =
        conn
        |> signed(signed_payload, @connect_secret)
        |> post("/webhooks/stripe/connect", sent_payload)

      assert response(conn, 400) == ""
    end

    test "answers a redelivery with 200 and records the event once" do
      %{"id" => event_id} = event = account_updated()
      payload = Jason.encode!(event)

      for _delivery <- 1..2 do
        conn =
          build_conn()
          |> signed(payload, @connect_secret)
          |> post("/webhooks/stripe/connect", payload)

        assert response(conn, 200) == ""
      end

      # The duplicate's answer is byte-identical, so the single row is what
      # shows the second delivery was not processed.
      assert Repo.aggregate(
               from(w in WebhookEvent, where: w.stripe_event_id == ^event_id),
               :count
             ) == 1
    end

    test "returns an empty 503 on a transient failure, and takes the redelivery up again" do
      account = insert(:connect_account, charges_enabled: false, last_account_event_at: nil)

      event =
        account_updated(%{
          "id" => account.provider_account_id,
          "charges_enabled" => "not-a-boolean"
        })

      payload = Jason.encode!(event)

      deliver = fn ->
        build_conn()
        |> signed(payload, @connect_secret)
        |> post("/webhooks/stripe/connect", payload)
      end

      assert response(deliver.(), 503) == ""

      # Released rather than left in progress. Probing it takes the slot, so
      # give it straight back for the redelivery.
      assert IdempotencyCache.reserve(event["id"]) == {:ok, :reserved}
      :ok = IdempotencyCache.release(event["id"])

      assert response(deliver.(), 503) == ""
    end

    test "acknowledges a permanently unusable event, and its redelivery" do
      payload = Jason.encode!(account_updated(%{}))

      for _delivery <- 1..2 do
        conn =
          build_conn()
          |> signed(payload, @connect_secret)
          |> post("/webhooks/stripe/connect", payload)

        assert response(conn, 200) == ""
      end
    end
  end
end
