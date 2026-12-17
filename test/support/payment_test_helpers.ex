defmodule Tymeslot.PaymentTestHelpers do
  @moduledoc """
  Stripe webhook payloads, and the signature a delivery carries.
  """

  @doc """
  Creates a mock Stripe checkout session event.
  """
  @spec mock_stripe_checkout_session(map()) :: map()
  def mock_stripe_checkout_session(attrs \\ %{}) do
    session_id = attrs[:session_id] || "cs_test_#{System.unique_integer([:positive])}"
    customer_id = attrs[:customer_id] || "cus_test_#{System.unique_integer([:positive])}"

    %{
      "id" => session_id,
      "object" => "checkout.session",
      "customer" => customer_id,
      "client_reference_id" => attrs[:client_reference_id],
      "metadata" => attrs[:metadata] || %{},
      "payment_status" => attrs[:payment_status] || "paid",
      "status" => attrs[:status] || "complete",
      "mode" => attrs[:mode] || "payment",
      "amount_total" => attrs[:amount_total] || 500
    }
  end

  @doc """
  Creates a mock Stripe webhook event.
  """
  @spec mock_stripe_webhook_event(String.t(), map()) :: map()
  def mock_stripe_webhook_event(type, data) do
    %{
      "id" => "evt_test_#{System.unique_integer([:positive])}",
      "object" => "event",
      "type" => type,
      "data" => %{
        "object" => data
      },
      "created" => System.system_time(:second)
    }
  end

  @doc """
  Generates a valid Stripe webhook signature for testing.
  """
  @spec generate_stripe_signature(String.t(), String.t()) :: String.t()
  def generate_stripe_signature(payload, secret) do
    timestamp = System.system_time(:second)
    signed_payload = "#{timestamp}.#{payload}"
    signature = Base.encode16(:crypto.mac(:hmac, :sha256, secret, signed_payload), case: :lower)
    "t=#{timestamp},v1=#{signature}"
  end
end
