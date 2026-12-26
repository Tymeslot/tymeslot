defmodule Tymeslot.MeetingPayments.Webhooks.PaymentCompletion do
  @moduledoc """
  The steps a completed checkout takes, shared by the booking of one meeting
  (`Webhooks.CheckoutCompleted`) and of a paid series
  (`Webhooks.SeriesCheckoutCompleted`), so the two cannot confirm a paid
  booking differently: recording the payment paid, the status a paid
  meeting moves to, its calendar job, the start still to come, the host
  still accepting bookings, and the charge id backfilled once committed.
  """

  require Logger

  alias Tymeslot.Auth
  alias Tymeslot.Bookings.CalendarJobs
  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.ChargeBackfill
  alias Tymeslot.MeetingPayments.PaymentTiming
  alias Tymeslot.MeetingPayments.Provider.Checkout
  alias Tymeslot.MeetingPayments.RefundedTotal
  alias Tymeslot.MeetingPayments.Telemetry
  alias Tymeslot.MeetingPayments.Workers.BackfillCharge
  alias Tymeslot.Meetings.Approval
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.UniqueInvitation
  alias Tymeslot.Meetings.UniqueSlot

  # The webhook is acknowledged whatever happens here: the payment is
  # recorded, and a charge id the provider could not give now is read later by
  # `Workers.BackfillCharge`, durably, rather than by rerunning the whole
  # completion. A checkout naming no payment has nothing to read.
  @spec backfill_charge_id(BookingPaymentSchema.t(), Checkout.t()) :: :ok
  def backfill_charge_id(payment, %Checkout{payment_id: payment_id}) do
    case ChargeBackfill.backfill(payment, payment_id) do
      {:ok, _updated} ->
        :ok

      {:error, :missing_payment_intent} ->
        Logger.warning("checkout.session.completed: no payment intent to read the charge from",
          payment_id: payment.id
        )

      {:error, reason} ->
        Logger.warning("checkout.session.completed: charge id backfill handed to a job",
          payment_id: payment.id,
          reason: LogFormat.reason(reason)
        )

        BackfillCharge.enqueue(payment, payment_id)
    end
  end

  # A payment that arrives once the meeting has started (a bank debit settling
  # days later, say) has nothing left to book. A series is asked by its first
  # session.
  @spec start_ahead(MeetingSchema.t()) :: :ok | {:refuse, :already_started, MeetingSchema.t()}
  def start_ahead(meeting) do
    if PaymentTiming.too_late?(meeting),
      do: {:refuse, :already_started, meeting},
      else: :ok
  end

  # A host whose account waits to be deleted takes no booking, even one whose
  # checkout was opened before the deletion was requested.
  @spec host_accepting(map()) :: :ok | {:refuse, :host_pending_deletion, map()}
  def host_accepting(%{organizer_user_id: user_id} = meeting) when is_integer(user_id) do
    if Auth.deletion_pending?(user_id),
      do: {:refuse, :host_pending_deletion, meeting},
      else: :ok
  end

  def host_accepting(_meeting), do: :ok

  # Payment clearing does not always mean the booking is on. The gate is read
  # from the meeting row, not the live meeting type: `approval_requested_at`
  # records the promise shown to the invitee at submission, and a host
  # toggling `requires_approval` while a Checkout session sits open (up to
  # 24h) must not change it. A gated row moves into the approval gate rather
  # than straight to confirmed, and the host's clock starts here, once the
  # money has cleared; its length is the window stamped at submission
  # (`Approval.restart_deadline/2`). Declining or letting it lapse refunds
  # the full remaining balance directly
  # (`Meetings.ApprovalRefunds.refund_unapproved_request/1`), with no
  # cancellation pipeline: the attendee never had a confirmed meeting to weigh
  # a partial refund against. The confirm branch nulls both approval columns
  # so a :confirmed row never carries a stale approval clock.
  @spec post_payment_status(map()) :: map()
  def post_payment_status(%{approval_requested_at: %DateTime{}} = meeting) do
    requested_at = DateTime.truncate(Clock.utc_now(), :second)

    %{
      status: :awaiting_approval,
      approval_requested_at: requested_at,
      approval_deadline_at: Approval.restart_deadline(meeting, requested_at)
    }
  end

  def post_payment_status(_meeting),
    do: %{status: :confirmed, approval_requested_at: nil, approval_deadline_at: nil}

  # Scheduled inside the same DB transaction as `mark_paid`/the meeting
  # transition: `CalendarJobs.schedule_job/2` inserts through Oban's
  # configured repo, which is this same `Repo`, so the insert commits
  # atomically with the payment/meeting state change. If the insert fails
  # (a transient DB error, not the absorbed unique-constraint conflict —
  # see `CalendarJobs.schedule_job/2`), rolling back here leaves the
  # booking_payment :pending and the meeting :awaiting_payment, so a
  # redelivery of this same event — no longer blocked by the
  # `last_event_id` replay guard, since that write rolled back too — or the
  # next `ReconcileAwaitingPayments` sweep can retry the whole transition.
  @spec schedule_calendar_creation(MeetingSchema.t()) :: {:ok, term()} | {:error, term()}
  def schedule_calendar_creation(meeting) do
    case CalendarJobs.schedule_job(meeting, "create") do
      {:ok, _status} = ok ->
        ok

      {:error, reason} ->
        Logger.error("checkout.session.completed: failed to schedule calendar job",
          meeting_id: meeting.id,
          reason: LogFormat.reason(reason)
        )

        {:error, reason}
    end
  end

  # A dispute or a refund made at the provider can be recorded before this
  # completion (a charge can be disputed or refunded the instant it is
  # captured), so the status is the one the money already given back implies
  # (`RefundedTotal.status_for/2`): `disputed` and the refunded statuses are
  # kept, and only a payment with nothing given back becomes `paid`.
  @spec mark_paid(BookingPaymentSchema.t(), String.t(), Checkout.t()) ::
          {:ok, BookingPaymentSchema.t()} | {:error, Ecto.Changeset.t()}
  def mark_paid(payment, event_id, %Checkout{payment_id: payment_id}) do
    case BookingPaymentQueries.update(payment, %{
           status: RefundedTotal.status_for(payment, payment.refunded_amount_cents),
           paid_at: DateTime.utc_now(:second),
           provider_payment_id: payment_id,
           last_event_id: event_id
         }) do
      {:ok, updated} = result ->
        Telemetry.emit_status_changed(payment.status, updated.status, :webhook_paid)
        result

      {:error, _changeset} = err ->
        err
    end
  end

  @doc """
  What becomes of a refused booking's payment, for its log line: a refund of
  what it has left, or nothing where it was refunded in full before this
  completion.
  """
  @spec refund_outcome(BookingPaymentSchema.t()) :: :already_refunded | :scheduled
  def refund_outcome(%{status: :refunded}), do: :already_refunded
  def refund_outcome(_paid), do: :scheduled

  @spec emit_payment_succeeded(BookingPaymentSchema.t(), MeetingSchema.t()) :: :ok
  def emit_payment_succeeded(paid, meeting),
    do: Telemetry.payment_succeeded(paid.currency, not is_nil(meeting.video_integration_id))

  @doc """
  The outcome of bringing an expired booking back for a late payment
  (`Scheduling.reinstate_with_conflict_check/2`): a slot taken since the
  expiry (a conflict, the slot or invitation index), or an organiser gone,
  calls `refund` to refund the payment instead; anything else is returned
  as it is.
  """
  @spec refund_if_slot_lost(term(), (-> term())) :: term()
  def refund_if_slot_lost({:error, reason}, refund)
      when reason in [:time_conflict, :organizer_required],
      do: refund.()

  def refund_if_slot_lost({:error, %Ecto.Changeset{} = changeset} = error, refund) do
    if UniqueInvitation.violation?(changeset) or UniqueSlot.violation?(changeset),
      do: refund.(),
      else: error
  end

  def refund_if_slot_lost(result, _refund), do: result
end
