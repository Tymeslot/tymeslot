defmodule Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.RefundUpdated do
  @moduledoc """
  Stripe's `refund.updated`, and the older `charge.refund.updated`, which
  carries the same refund object: a refund changed after Stripe accepted it.
  `Webhooks.RefundChanged` brings the payment's refunds in line.
  """

  @behaviour Tymeslot.Payments.Behaviours.WebhookHandler

  alias Tymeslot.MeetingPayments.Providers.Stripe.Objects
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.Envelope
  alias Tymeslot.MeetingPayments.Webhooks.RefundChanged
  alias Tymeslot.Payments.Behaviours.WebhookHandler

  @event_type "refund.updated"

  @impl WebhookHandler
  @spec handle(map()) :: WebhookHandler.result()
  def handle(event), do: Envelope.open(event, @event_type, &refund/1, &RefundChanged.handle/1)

  defp refund(%{"charge" => charge} = refund) when is_binary(charge), do: Objects.refund(refund)
  defp refund(_without_charge), do: :error
end
