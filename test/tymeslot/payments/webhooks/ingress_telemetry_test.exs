defmodule Tymeslot.Payments.Webhooks.IngressTelemetryTest do
  # async: false: the handler registry is read from application env.
  use Tymeslot.DataCase, async: false

  @moduletag :payments
  @moduletag :webhooks
  @moduletag sync: :app_env

  import ExUnit.CaptureLog
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Payments.Webhooks.Ingress
  alias Tymeslot.PaymentTestHelpers
  alias Tymeslot.Test.TelemetryCapture

  @platform_secret "whsec_ingress_telemetry_platform"
  @connect_secret "whsec_ingress_telemetry_connect"
  @webhook_stop [:tymeslot, :payments, :webhook, :stop]
  @webhook_exception [:tymeslot, :payments, :webhook, :exception]

  defmodule OkHandler do
    @behaviour Tymeslot.Payments.Behaviours.WebhookHandler

    alias Tymeslot.Payments.Behaviours.WebhookHandler

    @impl WebhookHandler
    def handle(_event), do: {:ok, %{}}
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
    def handle(_event), do: raise("a bug")
  end

  defmodule PlatformRegistry do
    @behaviour Tymeslot.Payments.Behaviours.WebhookRegistry

    alias Tymeslot.AppEnv
    alias Tymeslot.Payments.Behaviours.WebhookRegistry

    @impl WebhookRegistry
    def handler_for("checkout.session.completed"),
      do: AppEnv.fetch_env!(:tymeslot, :ingress_test_handler)

    def handler_for(_event_type), do: nil
  end

  setup do
    with_scoped_config(:tymeslot,
      stripe_webhook_secret: @platform_secret,
      stripe_connect_webhook_secret: @connect_secret,
      platform_webhook_registry: PlatformRegistry,
      ingress_test_handler: OkHandler
    )

    %{ref: TelemetryCapture.attach([@webhook_stop, @webhook_exception])}
  end

  defp deliver(endpoint, event, secret \\ nil) do
    body = Jason.encode!(event)
    secret = secret || if endpoint == :platform, do: @platform_secret, else: @connect_secret
    Ingress.process(endpoint, body, PaymentTestHelpers.generate_stripe_signature(body, secret))
  end

  defp checkout_completed do
    %{
      "id" => "evt_#{System.unique_integer([:positive])}",
      "type" => "checkout.session.completed",
      "created" => 1_700_000_000,
      "livemode" => false,
      "data" => %{"object" => %{"id" => "cs_ingress", "mode" => "subscription"}}
    }
  end

  test "a processed delivery and its redelivery are told apart", %{ref: ref} do
    event = checkout_completed()

    assert {:ok, :processed} = deliver(:platform, event)

    assert_received {@webhook_stop, ^ref, %{duration: _duration},
                     %{endpoint: :platform, result: :processed}}

    assert {:ok, :duplicate} = deliver(:platform, event)

    assert_received {@webhook_stop, ^ref, %{duration: _duration},
                     %{endpoint: :platform, result: :duplicate}}

    refute_received {@webhook_stop, ^ref, _measurements, _metadata}
  end

  test "the endpoint is reported as it was delivered to", %{ref: ref} do
    connect =
      Map.merge(checkout_completed(), %{
        "type" => "charge.succeeded",
        "account" => "acct_1",
        "data" => %{"object" => %{"id" => "ch_connect"}}
      })

    capture_log(fn -> assert {:ok, :processed} = deliver(:connect, connect) end)

    assert_received {@webhook_stop, ^ref, _measurements,
                     %{endpoint: :connect, result: :processed}}
  end

  test "a handler's retryable and permanent failures are reported", %{ref: ref} do
    with_scoped_config(:tymeslot, ingress_test_handler: TimingOutHandler)

    capture_log(fn ->
      assert {:error, :retry_later} = deliver(:platform, checkout_completed())
    end)

    assert_received {@webhook_stop, ^ref, _measurements,
                     %{endpoint: :platform, result: :retry_later}}

    with_scoped_config(:tymeslot, ingress_test_handler: RefusingHandler)

    capture_log(fn ->
      assert {:error, :permanent} = deliver(:platform, checkout_completed())
    end)

    assert_received {@webhook_stop, ^ref, _measurements,
                     %{endpoint: :platform, result: :permanent}}
  end

  test "a rejected signature, a bad payload and an unconfigured endpoint are reported",
       %{ref: ref} do
    capture_log(fn ->
      assert {:error, :invalid_signature} =
               deliver(:platform, checkout_completed(), @connect_secret)

      body = "not json"
      signature = PaymentTestHelpers.generate_stripe_signature(body, @platform_secret)
      assert {:error, :invalid_payload} = Ingress.process(:platform, body, signature)

      with_scoped_config(:tymeslot, stripe_connect_webhook_secret: "")
      assert {:error, :not_configured} = deliver(:connect, checkout_completed())
    end)

    for result <- [:invalid_signature, :invalid_payload, :not_configured] do
      assert_received {@webhook_stop, ^ref, _measurements, %{result: ^result}}
    end
  end

  test "a handler that raises is answered as a retry, so the span stops rather than raises",
       %{ref: ref} do
    with_scoped_config(:tymeslot, ingress_test_handler: BrokenHandler)

    capture_log(fn ->
      assert {:error, :retry_later} = deliver(:platform, checkout_completed())
    end)

    assert_received {@webhook_stop, ^ref, _measurements,
                     %{endpoint: :platform, result: :retry_later}}

    refute_received {@webhook_exception, ^ref, _measurements, _metadata}
  end
end
