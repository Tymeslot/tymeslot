defmodule Tymeslot.Payments.Telemetry do
  @moduledoc """
  Telemetry for Stripe webhook deliveries as they arrive, before any handler
  runs.

  `[:tymeslot, :payments, :webhook]` is a span around one delivery to one
  endpoint (`Tymeslot.Payments.Webhooks.Ingress.process/3`). Its metadata
  carries the `endpoint` and, on `:stop`, the `result` the delivery was
  answered with. A delivery that raises ends the span with `:exception`.

  One delivery is one span, whatever the handler's own span
  (`Tymeslot.MeetingPayments.Telemetry.span_webhook/2`) reports for it, so a
  redelivered event, a rejected signature or an unconfigured endpoint is
  visible here and nowhere else.
  """

  alias Tymeslot.Payments.Webhooks.Ingress

  @webhook_event [:tymeslot, :payments, :webhook]

  @typedoc "How a delivery was answered; `:other` is a result outside this set."
  @type webhook_result ::
          :processed
          | :duplicate
          | :retry_later
          | :permanent
          | :not_configured
          | :invalid_signature
          | :invalid_payload
          | :other

  @doc """
  Wraps the processing of one delivery to `endpoint` in the webhook span and
  returns what `fun` returned.
  """
  @spec span_webhook(Ingress.endpoint(), (-> result)) :: result when result: term()
  def span_webhook(endpoint, fun)
      when endpoint in [:platform, :connect] and is_function(fun, 0) do
    :telemetry.span(@webhook_event, %{endpoint: endpoint}, fn ->
      result = fun.()
      {result, %{endpoint: endpoint, result: webhook_result(result)}}
    end)
  end

  @spec webhook_result(term()) :: webhook_result()
  defp webhook_result({:ok, :processed}), do: :processed
  defp webhook_result({:ok, :duplicate}), do: :duplicate
  defp webhook_result({:error, :retry_later}), do: :retry_later
  defp webhook_result({:error, :permanent}), do: :permanent
  defp webhook_result({:error, :not_configured}), do: :not_configured
  defp webhook_result({:error, :invalid_signature}), do: :invalid_signature
  defp webhook_result({:error, :invalid_payload}), do: :invalid_payload
  defp webhook_result(_other), do: :other
end
