defmodule TymeslotWeb.Telemetry.PaymentMetricsTest do
  use ExUnit.Case, async: true

  @moduletag :payments
  @moduletag :unit

  alias TymeslotWeb.Telemetry.PaymentMetrics

  defp stripe_request_tags(metadata) do
    metric =
      Enum.find(
        PaymentMetrics.metrics(),
        &(&1.name == [:tymeslot, :integrations, :stripe, :request, :stop, :count])
      )

    metric.tag_values.(metadata)
  end

  describe "the Stripe request counter's error_type tag" do
    test "is none for a call that succeeded" do
      assert %{operation: :create_refund, error_type: "none"} =
               stripe_request_tags(%{operation: :create_refund, error_type: nil})
    end

    test "keeps the error types Stripe documents and the client's connection error" do
      for type <-
            ~w(api_error card_error idempotency_error invalid_request_error api_connection_error) do
        assert %{error_type: ^type} =
                 stripe_request_tags(%{operation: :create_refund, error_type: type})
      end
    end

    test "reduces any other type to other, so a new one is not a new series" do
      assert %{operation: :create_refund, error_type: "other"} =
               stripe_request_tags(%{operation: :create_refund, error_type: "brand_new_error"})
    end
  end
end
