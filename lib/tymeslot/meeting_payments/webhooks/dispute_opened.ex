defmodule Tymeslot.MeetingPayments.Webhooks.DisputeOpened do
  @moduledoc """
  Handles a dispute of a charge being opened (`Provider.Dispute`).

  Transitions the matching booking_payment to `disputed` while preserving
  `refunded_amount_cents`, and enqueues the host dispute notification
  email so the host can act on the dispute in the provider's
  dashboard.

  A dispute that arrives already settled in the host's favour (an
  inquiry stopped before it became a chargeback, say) is ignored: no report
  of its close need follow it, so marking the payment
  `disputed` would leave it there for good, and the host has nothing to
  answer.

  A dispute the payment already records as closed is ignored too. A provider
  can deliver the opening after the close that settled it (out of order, or as
  a retry of a failed delivery), and the late event still carries the open
  status it was created with. Applying it would reopen a settled dispute that
  no further event will close, and email the host about it a second time. The
  guard keys on the dispute id (`provider_dispute_id`, `dispute_closed_at`),
  not on the row's status: a refund keeps a payment `disputed`, so the status
  alone cannot tell a live dispute from a stale event.

  Idempotent on `last_event_id`.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.Provider.Dispute
  alias Tymeslot.MeetingPayments.Provider.Event
  alias Tymeslot.MeetingPayments.Telemetry
  alias Tymeslot.MeetingPayments.Webhooks.LockedPayment
  alias Tymeslot.MeetingPayments.Webhooks.PaymentLookup
  alias Tymeslot.Payments.Behaviours.WebhookHandler
  alias Tymeslot.Workers.SendChargeDisputeOpened

  @doc "Marks the payment whose charge `event` reports disputed."
  @spec handle(Event.t(Dispute.t())) :: WebhookHandler.result()
  def handle(%Event{object: %Dispute{}} = event) do
    Telemetry.span_webhook(event.type, fn -> do_handle(event) end)
  end

  defp do_handle(%Event{id: event_id, object: dispute} = event) do
    case PaymentLookup.find_for_charge(event) do
      {:error, reason} ->
        {{:error, :retry_later, reason}, :error}

      nil ->
        Logger.info("charge.dispute.created: no booking_payment matched",
          charge_id: dispute.charge_id
        )

        {:ok, :ok}

      %BookingPaymentSchema{last_event_id: ^event_id} ->
        {:ok, :idempotent_replay}

      payment when dispute.outcome == :won ->
        Logger.info("charge.dispute.created: dispute already settled for the host, ignored",
          booking_payment_id: payment.id,
          dispute_status: dispute.status
        )

        {:ok, :ok}

      payment ->
        classify(mark_disputed(payment, event_id, dispute))
    end
  end

  defp classify(:ok), do: {:ok, :ok}
  defp classify({:error, reason}), do: {{:error, :retry_later, reason}, :error}

  # Written to the locked row (`LockedPayment`); the email is enqueued only
  # once the dispute status has committed, and not at all for a replay or
  # for a dispute the row already records as closed.
  defp mark_disputed(payment, event_id, %Dispute{id: dispute_id} = dispute) do
    result =
      LockedPayment.run(payment, event_id, fn
        %BookingPaymentSchema{provider_dispute_id: ^dispute_id, dispute_closed_at: %DateTime{}}
        when is_binary(dispute_id) ->
          {:ok, :dispute_already_closed}

        locked ->
          attrs = %{
            status: :disputed,
            last_event_id: event_id,
            provider_dispute_id: dispute_id,
            dispute_closed_at: nil
          }

          case BookingPaymentQueries.update(locked, attrs) do
            {:ok, updated} -> {:ok, {locked.status, updated}}
            {:error, _changeset} = error -> error
          end
      end)

    case result do
      {:ok, :idempotent_replay} ->
        :ok

      {:ok, :dispute_already_closed} ->
        Logger.info("charge.dispute.created: dispute already closed, ignored",
          booking_payment_id: payment.id,
          dispute_id: dispute_id
        )

        :ok

      {:ok, {old_status, updated}} ->
        Telemetry.emit_status_changed(old_status, updated.status, :webhook_dispute_created)
        enqueue_dispute_email(updated, dispute)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp enqueue_dispute_email(payment, dispute) do
    case %{
           booking_payment_id: payment.id,
           reason: dispute.reason
         }
         |> SendChargeDisputeOpened.new()
         |> Oban.insert() do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to enqueue dispute email",
          booking_payment_id: payment.id,
          reason: LogFormat.reason(reason)
        )

        :ok
    end
  end
end
