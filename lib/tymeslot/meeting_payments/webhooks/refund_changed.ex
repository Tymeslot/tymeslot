defmodule Tymeslot.MeetingPayments.Webhooks.RefundChanged do
  @moduledoc """
  Handles a refund that changed after its provider accepted it
  (`Provider.Refund`), as Stripe reports with `refund.updated`. A
  bank-backed refund can end failed or canceled days later, the money going
  back to the host, which a charge's refunds made
  (`Webhooks.RefundsReported`) never say, as its total is never lowered.

  The refund is read again from the provider, so it is reconciled as it
  stands now and with the charge's refunded total (`Refunds.reconcile/2`): a
  refund recorded as made is taken off the refunded total and reported, a
  pending one is settled, one made in the provider's dashboard is recorded.
  Every step acts only on a refund not yet in the state reported, so a
  replayed event does nothing.

  A read a redelivery may get past answers `:retry_later`. One the provider
  refuses for good leaves only the event's copy, which carries no charge
  total: a refund it reports ended is still settled from it, as that needs
  none, and a committed one is left to the refund's attempts and
  `Webhooks.RefundsReported`.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.MeetingPayments.Provider.Event
  alias Tymeslot.MeetingPayments.Provider.Refund
  alias Tymeslot.MeetingPayments.Providers
  alias Tymeslot.MeetingPayments.Refunds
  alias Tymeslot.MeetingPayments.Telemetry
  alias Tymeslot.MeetingPayments.Webhooks.PaymentLookup
  alias Tymeslot.Payments.Behaviours.WebhookHandler

  @doc "Brings the payment's refunds in line with the refund `event` reports."
  @spec handle(Event.t(Refund.t())) :: WebhookHandler.result()
  def handle(%Event{object: %Refund{}} = event) do
    Telemetry.span_webhook(event.type, fn -> do_handle(event) end)
  end

  defp do_handle(%Event{object: refund} = event) do
    case PaymentLookup.find_for_charge(event) do
      {:error, reason} ->
        {{:error, :retry_later, reason}, :error}

      nil ->
        Logger.info("refund.updated: no booking_payment matched",
          charge_id: refund.charge_id,
          stripe_refund_id: refund.id
        )

        {:ok, :ok}

      payment ->
        with {:ok, refunds} <- current(refund, payment),
             :ok <- Refunds.reconcile(payment, refunds) do
          {:ok, :ok}
        else
          {:error, reason} -> {{:error, :retry_later, reason}, :error}
        end
    end
  end

  defp current(%Refund{id: id} = refund, payment) when is_binary(id) do
    provider = Providers.module_for(payment)

    case provider.fetch_refund(id, payment.provider_account_id) do
      {:ok, current} ->
        {:ok, [current]}

      {:error, reason} = error ->
        if provider.error_kind(reason) == :transient do
          error
        else
          Logger.warning("refund.updated: the refund cannot be read again, reconciled as sent",
            stripe_refund_id: id,
            reason: LogFormat.reason(reason)
          )

          {:ok, Enum.filter([refund], &Refund.ended?/1)}
        end
    end
  end

  defp current(_refund, _payment), do: {:ok, []}
end
