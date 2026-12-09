defmodule Tymeslot.Meetings.CommittedStep do
  @moduledoc """
  Runs a best-effort step after a meeting's transition has committed, shared
  by `Tymeslot.Meetings.Approval`, `Tymeslot.Meetings.ApprovalRelease`,
  `Tymeslot.Bookings.Cancel` and `Tymeslot.Meetings.ProviderRelease`.
  """

  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.Meetings.MeetingDeliveryQueries
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting
  alias Tymeslot.Notifications.DispatchInTransactionError

  @doc """
  Runs `fun` for a meeting whose row is already committed (confirmed by
  `Approval`, released by `ApprovalRelease`, cancelled by `Cancel`, expired by
  `RescheduleRequestExpiry`) and cannot be undone by a caller retrying.

  A crash in one step must not stop the next, nor turn a real approval or
  release into an `{:error, ...}` the caller has to explain: the transition
  already succeeded, and each step is independently retried or logged by its
  own module on an ordinary `{:error, _}`. This only guards against the
  unexpected raise; `{:error, _}` returns are each module's own job to log.
  A fan-out dispatched inside a transaction is not one: it is a caller wired
  up wrong, and is let through to fail loudly.

  So is any crash inside a transaction, as when
  `Tymeslot.BookingSeries.Cancel` cancels several sessions in one: nothing
  has committed there, and a database error has already left the
  transaction unable to commit.
  """
  @spec run(Meeting.t(), String.t(), (-> term())) :: term()
  def run(meeting, step, fun) do
    fun.()
  rescue
    exception in DispatchInTransactionError ->
      reraise exception, __STACKTRACE__

    exception ->
      if MeetingDeliveryQueries.in_transaction?(), do: reraise(exception, __STACKTRACE__)

      ErrorTracking.report_error(exception, __STACKTRACE__, %{step: step, meeting_id: meeting.id})
  end
end
