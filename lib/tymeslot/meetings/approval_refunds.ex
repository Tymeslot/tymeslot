defmodule Tymeslot.Meetings.ApprovalRefunds do
  @moduledoc """
  The refund owed when a held booking request ends without becoming a
  meeting (declined, expired or withdrawn): `refund_unapproved_request/1`
  for a single booking, `refund_unapproved_series/2` for a series, whose
  one payment is refunded once, whole.

  Both are called by the release (`Tymeslot.Meetings.ApprovalRelease`,
  `Tymeslot.BookingSeries.Approval`) inside its own transaction, once the
  meetings are released and so locked: the refund and the job that makes it
  commit with the release or not at all, so a server stopped right after it
  leaves no released request whose refund was forgotten. The payment is
  locked after the meetings, the order a cancellation takes too. Nothing is
  asked of the provider here. A fault recording the refund raises and undoes
  the release, leaving the request to be answered again.

  A payment that can no longer be refunded undoes nothing. It is returned as
  an outcome, for `report/1` once the release has committed.
  """

  require Logger

  alias Tymeslot.BookingSeries.SeriesSchema
  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.MeetingPayments.BookingPayments
  alias Tymeslot.MeetingPayments.Refunds
  alias Tymeslot.MeetingPayments.RefundSchema
  alias Tymeslot.Meetings.ApprovalRelease
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting

  @typedoc """
  What a release did about its payment: the refund it recorded, `:none` when
  none is owed or it is left to the host, or the context of a refund
  somebody has to make by hand.
  """
  @type outcome ::
          {:ok, RefundSchema.t() | :none} | {:refused, Refunds.refusal(), map()}

  @doc """
  Refunds in full a held request that ended without becoming a meeting —
  unless it was one already.

  A booking that was paid for but never approved gave the attendee nothing,
  so the full remaining balance goes back automatically: there is no
  confirmed meeting to weigh against a partial refund, and so no host-facing
  choice to offer (contrast `Meetings.Cancellation`, which cancels a meeting
  the attendee did get to have and lets the host choose none, partial, or
  full). That contrast breaks for a request that re-entered the gate: a
  reschedule of an already-`:confirmed`, paid meeting resets it to
  `:awaiting_approval` (`Tymeslot.Bookings.RescheduleGate.attributes/3`),
  and if that re-request is then declined or expires, there genuinely *is*
  a confirmed meeting to weigh against a partial refund — the one the
  attendee already had, activated, and were told about. Auto-refunding it in full would make
  that choice for the host silently, so this checks `first_announced_at` and
  skips the automatic refund when it is set, leaving the payment refundable
  from the dashboard's payments screen instead. A payment row that was never
  actually paid is quietly skipped, since it has nothing to refund.

  It has to be `first_announced_at` and not `announced_at`: the re-gating
  reschedule clears `announced_at` on purpose, so that the host's second
  approval can claim the announcement fan-out for the new time
  (`Bookings.Reschedule`), and reading the claim here would therefore find it
  empty on exactly the meetings this rule is about.

  `Tymeslot.Meetings.ApprovalRelease` calls it for every way a held request stops
  being held: `decline/2` and `expire/1` (via its `after_release/1`), and
  `withdraw/2`, for an invitee's own withdrawal and for an externally-deleted
  hold. The refund is made by its job, so it is retried however the release
  was reached.
  """
  @spec refund_unapproved_request(Meeting.t()) :: outcome()
  def refund_unapproved_request(meeting) do
    case BookingPayments.payment_for_meeting(meeting.id) do
      # One payment paid for every session of a series, so releasing one
      # session must never refund it whole. A series is released whole, and
      # refunded once, by `refund_unapproved_series/2`.
      %{series_id: series_id} when is_binary(series_id) -> {:ok, :none}
      %{paid_at: %DateTime{}} = payment -> refund_or_defer(payment, meeting)
      _unpaid_or_missing -> {:ok, :none}
    end
  end

  @doc """
  Refunds in full the one payment of a series held for approval that ended
  without becoming a booking (declined, expired or withdrawn), once, after
  its sessions are released. `released` are the sessions that release took.

  The same rule as `refund_unapproved_request/1`: nothing is refunded
  automatically when a released session had been a confirmed meeting before
  (a reschedule sent it back through the gate), and a payment never paid is
  skipped.
  """
  @spec refund_unapproved_series(SeriesSchema.t(), [Meeting.t()]) :: outcome()
  def refund_unapproved_series(%SeriesSchema{id: series_id}, [first | _rest] = released) do
    case BookingPayments.payment_for_series(series_id) do
      %{paid_at: %DateTime{}} = payment ->
        case Enum.reject(released, &ApprovalRelease.refunds_on_release?/1) do
          [] -> refund_remaining(payment, first)
          [announced | _rest] -> refund_or_defer(payment, announced)
        end

      _unpaid_or_missing ->
        {:ok, :none}
    end
  end

  defp refund_or_defer(payment, meeting) do
    if ApprovalRelease.refunds_on_release?(meeting) do
      refund_remaining(payment, meeting)
    else
      Logger.info(
        "Skipping automatic refund: request was a confirmed meeting before re-entering the approval gate",
        meeting_id: meeting.id,
        payment_id: payment.id
      )

      {:ok, :none}
    end
  end

  # Only a payment read as paid gets here, so no completion of its checkout,
  # which locks the payment before the meeting, can hold its lock.
  defp refund_remaining(payment, meeting) do
    case Refunds.request_release_refund(payment.id) do
      {:ok, _refund_or_none} = recorded ->
        recorded

      {:refused, reason, owed_cents} ->
        {:refused, reason,
         %{meeting_id: meeting.id, payment_id: payment.id, amount_cents: owed_cents}}

      # Deleted since it was read, with the host's account.
      {:error, :not_found} ->
        {:ok, :none}
    end
  end

  @doc """
  Reports a refund the release owed and the payment no longer allows, once
  the release has committed. The approval window can run up to 336 hours, so
  an expired request can plausibly fall outside the provider's own refund
  window. The attendee has paid for a booking that will not happen, so it is
  recorded for the operator to refund by hand; a new error raises an admin
  alert.
  """
  @spec report(outcome()) :: :ok
  def report({:ok, _refund_or_none}), do: :ok

  def report({:refused, reason, context}) do
    ErrorTracking.report_error(reason, nil, context)
    :ok
  end
end
