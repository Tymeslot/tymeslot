defmodule Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.ChargeRefunded do
  @moduledoc """
  Stripe's `charge.refunded`: a refund was made of a charge.
  `Webhooks.RefundsReported` records it.
  """

  @behaviour Tymeslot.Payments.Behaviours.WebhookHandler

  alias Tymeslot.MeetingPayments.Providers.Stripe.Objects
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.Envelope
  alias Tymeslot.MeetingPayments.Webhooks.RefundsReported
  alias Tymeslot.Payments.Behaviours.WebhookHandler

  @event_type "charge.refunded"

  @impl WebhookHandler
  @spec handle(map()) :: WebhookHandler.result()
  def handle(event), do: Envelope.open(event, @event_type, &charge/1, &RefundsReported.handle/1)

  defp charge(%{"id" => id} = charge) when is_binary(id), do: Objects.charge(charge)
  defp charge(_unidentified), do: :error
end
