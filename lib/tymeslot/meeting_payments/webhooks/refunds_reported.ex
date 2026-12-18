defmodule Tymeslot.MeetingPayments.Webhooks.RefundsReported do
  @moduledoc """
  Handles a charge whose refunds its provider reports (`Provider.Charge`),
  as Stripe does with `charge.refunded` whenever one is made.

  First reconciles the payment's recorded refunds with the charge's refunds
  (`Refunds.reconcile/2`): a refund an attempt left pending is settled, one
  made in the provider's dashboard is recorded, and one ended since it was
  counted is taken off. The refunds are the report's own where it carries
  them, and are listed from the provider otherwise; a list a redelivery may
  get past answers `:retry_later`, one the provider refuses for good is
  logged and the reconcile skipped.

  Then records the charge's cumulative refunded total as the payment's
  refunds made (`refunds_made_cents`), and sets
  `refunded_amount_cents` and `status` from them: the charge counts
  refunds only, so what a lost dispute took is added (`RefundedTotal`).
  The total never lowers the refunds, so a late or replayed event cannot
  undo a refund recorded since; a failed refund comes off only as it is
  settled failed (`Refunds.Settlement`), as the reconcile does.
  Nor may a late report put one back: refunds since reported ended are taken
  off the reported total (`Refunds.stale_committed_cents/2`)
  under the payment's row lock, so a refund failed between the report's
  reading and the write is not counted again. Listed refunds are read before
  the lock too, so the same holds for them.
  The reconcile runs first because the event id is recorded with the
  total: a redelivery after a failed reconcile repeats both, and one after
  success is a no-op.

  Status transitions:
    * full refund (all of `amount_cents`) → `refunded`
    * partial refund (more than none of it) → `partially_refunded`
    * `disputed` is preserved — refunds during a dispute reconciliation
      track the cumulative amount but never overwrite the dispute status
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.Provider.Charge
  alias Tymeslot.MeetingPayments.Provider.Event
  alias Tymeslot.MeetingPayments.Providers
  alias Tymeslot.MeetingPayments.RefundedTotal
  alias Tymeslot.MeetingPayments.Refunds
  alias Tymeslot.MeetingPayments.Telemetry
  alias Tymeslot.MeetingPayments.Webhooks.LockedPayment
  alias Tymeslot.MeetingPayments.Webhooks.PaymentLookup
  alias Tymeslot.Payments.Behaviours.WebhookHandler

  @doc "Records the refunds the charge `event` reports."
  @spec handle(Event.t(Charge.t())) :: WebhookHandler.result()
  def handle(%Event{object: %Charge{}} = event) do
    Telemetry.span_webhook(event.type, fn -> do_handle(event) end)
  end

  defp do_handle(%Event{id: event_id, object: charge} = event) do
    case PaymentLookup.find_for_charge(event) do
      {:error, reason} ->
        {{:error, :retry_later, reason}, :error}

      nil ->
        Logger.info("charge.refunded: no booking_payment matched", charge_id: charge.charge_id)
        {:ok, :ok}

      %BookingPaymentSchema{last_event_id: ^event_id} ->
        {:ok, :idempotent_replay}

      payment ->
        with {:ok, refunds, charge_total} <- charge_refunds(charge, payment),
             :ok <- Refunds.reconcile(payment, refunds) do
          classify(update_payment(payment, event_id, refunds, charge_total))
        else
          {:error, reason} -> {{:error, :retry_later, reason}, :error}
        end
    end
  end

  # The charge's refunds and its refunded total as the provider reported them.
  # Each refund carries the total a refund settled from it records
  # (`Refunds.Settlement.settle_succeeded/2`): refunds the report carried are
  # given its total less what has ended since, and listed ones are listed
  # with theirs.
  defp charge_refunds(%Charge{refunds: refunds, refunded_cents: total}, payment)
       when is_list(refunds) do
    current = current_total(payment, refunds, total)
    {:ok, Enum.map(refunds, &%{&1 | charge_refunded_cents: current}), total}
  end

  defp charge_refunds(%Charge{charge_id: charge_id, refunded_cents: total}, payment) do
    provider = Providers.module_for(payment)

    case provider.list_refunds(charge_id, payment.provider_account_id) do
      {:ok, %{refunds: refunds}} ->
        {:ok, refunds, Enum.find_value(refunds, total, & &1.charge_refunded_cents)}

      {:error, reason} = error ->
        if provider.error_kind(reason) == :transient do
          error
        else
          Logger.warning("charge.refunded: the charge's refunds cannot be listed, not reconciled",
            charge_id: charge_id,
            reason: LogFormat.reason(reason)
          )

          {:ok, [], total}
        end
    end
  end

  # `total`, reported with `refunds`, less the refunds it counts that have
  # been reported ended since. Only refunds recorded as ended come off: a
  # dashboard refund the charge total alone counts stays in it.
  defp current_total(payment, refunds, total),
    do: max(total - Refunds.stale_committed_cents(payment, refunds), 0)

  defp classify(:ok), do: {:ok, :ok}
  defp classify({:error, reason}), do: {{:error, :retry_later, reason}, :error}

  # Decided from the locked row (`LockedPayment`), so a concurrent refund
  # or dispute handler cannot have its committed amount written over, and
  # a refund failed since `refunds` were read is already recorded as failed.
  defp update_payment(payment, event_id, refunds, charge_total) do
    result =
      LockedPayment.run(payment, event_id, fn locked ->
        amount_refunded = current_total(locked, refunds, charge_total)
        figures = RefundedTotal.with_reported_total(locked, amount_refunded)

        case BookingPaymentQueries.update(locked, Map.put(figures, :last_event_id, event_id)) do
          {:ok, updated} -> {:ok, {locked.status, updated.status}}
          {:error, _changeset} = error -> error
        end
      end)

    case result do
      {:ok, :idempotent_replay} ->
        :ok

      {:ok, {old_status, new_status}} ->
        Telemetry.emit_status_changed(old_status, new_status, :webhook_charge_refunded)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end
end
