defmodule Tymeslot.Meetings.CommittedStep do
  @moduledoc """
  Runs a best-effort step after a meeting's transition has committed, shared
  by `Tymeslot.Meetings.ApprovalRelease` and `Tymeslot.Bookings.Cancel`.
  """

  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.Meetings.MeetingDeliveryQueries
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting

  @doc """
  Runs `fun` for a meeting whose row is already committed (released by
  `ApprovalRelease`, cancelled by `Cancel`) and cannot be undone by a caller
  retrying.

  A crash in the step must not turn a real release or cancellation into an
  `{:error, ...}` the caller has to explain: the transition already succeeded,
  and each step is independently retried or logged by its own module on an
  ordinary `{:error, _}`. This only guards against the unexpected raise;
  `{:error, _}` returns are each module's own job to log.

  A crash inside a transaction is let through, as when
  `Tymeslot.BookingSeries.Cancel` cancels several sessions in one: nothing
  has committed there, and a database error has already left the
  transaction unable to commit.
  """
  @spec run(Meeting.t(), String.t(), (-> term())) :: term()
  def run(meeting, step, fun) do
    fun.()
  rescue
    exception ->
      if MeetingDeliveryQueries.in_transaction?(), do: reraise(exception, __STACKTRACE__)

      ErrorTracking.report_error(exception, __STACKTRACE__, %{step: step, meeting_id: meeting.id})
  end
end
