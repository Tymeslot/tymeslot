defmodule Tymeslot.Integrations.Calendar.Shared.CancellationCheck do
  @moduledoc """
  The rules a provider's sync shares when it looks a booking's event up
  before cancelling the booking for the event's deletion
  (`Google.CancelledBookings`, `CalDAV.MissingBookings`,
  `Outlook.MissingBookings`).

  An event reported gone may only have been moved to another calendar, and a
  cancellation tells the guest at once and cannot be taken back. A lookup
  that fails therefore never counts as an answer: one that failed for the
  moment (`passing_failure?/1`) is made again by a later run, and one the
  provider refuses outright leaves the booking standing. A missed cancellation
  leaves the owner a booking to cancel by hand, so they are told that the event
  is gone (`Tymeslot.Meetings.ExternalCalendar.notify_event_missing/1`). Google
  also asks for events its report may not be about, in the calendar of a
  booking made elsewhere: refused there, it tells nobody, since the event may
  well still stand.
  """

  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.BreakerOutcome
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.MeetingState

  # The call was never sent, or its answer never came.
  @unsent [
    :circuit_open,
    :circuit_breaker_error,
    :lock_timeout,
    :server_unresponsive,
    :token_refresh_refused
  ]

  @doc """
  Whether the deletion of `meeting`'s event would cancel it: one that is over,
  whose event is not expected, or was deleted by Tymeslot itself and not
  written again yet, stays as it is, so no lookup is needed.
  """
  @spec cancellable?(MeetingSchema.t()) :: boolean()
  def cancellable?(meeting) do
    MeetingState.expects_calendar_event?(meeting) and
      not CalendarEventMapping.deleted?(meeting) and
      DateTime.after?(meeting.end_time, Clock.utc_now())
  end

  @doc """
  Whether a lookup that failed with `reason` may succeed when made again
  later, rather than being refused every time.
  """
  @spec passing_failure?(term()) :: boolean()
  def passing_failure?(reason) do
    reason in @unsent or BreakerOutcome.transient?(reason) or
      BreakerOutcome.client_rejected?(reason)
  end
end
