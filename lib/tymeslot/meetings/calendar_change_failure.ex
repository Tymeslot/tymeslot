defmodule Tymeslot.Meetings.CalendarChangeFailure do
  @moduledoc """
  Tells a meeting's owner that their calendar is out of step with it, once
  `Tymeslot.Workers.CalendarEventWorker` has given up on a change to its event:
  a booking that moved may still show its earlier time there, and one that was
  cancelled may still block its time.

  A create that fails is reported by `Tymeslot.Meetings.CalendarEventSync`,
  unless it found an event already there and was carried on as an update.
  """

  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.Events, as: CalendarEvents
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Meetings.CalendarSyncFailure
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.MeetingState

  @typedoc """
  What the calendar was to be told: that the event is now as the booking is, or
  that there is none.
  """
  @type change :: :update | :delete

  # A connection newly flagged for a refused write sends its owner an email of
  # its own; one flagged before does not, and its refusal is `:access_refused`
  # (`Calendar.Management.settle_refused_write/2`).
  @told_otherwise [:unauthorized, :meeting_not_found]

  @doc """
  Emails the owner that the `action` of a job was given up on for `reason`,
  unless they are told in another way, have no calendar to write to, or the
  change no longer matters (`outstanding?/2`).
  """
  @spec report(term(), String.t(), term()) :: :ok
  def report(meeting_id, action, reason) do
    with false <- reason in @told_otherwise or CalendarEvents.no_calendar_error?(reason),
         {:ok, meeting} <- MeetingQueries.get_meeting(meeting_id),
         change when change in [:update, :delete] <- change(action, reason, meeting),
         true <- outstanding?(meeting, change) do
      CalendarSyncFailure.notify_owner(meeting, stated(reason), change)
    end

    :ok
  end

  @doc """
  Whether the owner still has to make `change` by hand: the meeting is not
  over, and has not been cancelled since its event was to be written or
  updated, or booked again since it was to be deleted. An event that was to be
  written (`:create`) must not have been written since either.
  """
  @spec outstanding?(MeetingSchema.t(), :create | change()) :: boolean()
  def outstanding?(meeting, change) do
    MeetingState.expects_calendar_event?(meeting) == (change != :delete) and
      not (change == :create and CalendarEventMapping.recorded?(meeting)) and
      DateTime.after?(meeting.end_time, Clock.utc_now())
  end

  defp change("update", _reason, _meeting), do: :update
  defp change("delete", _reason, _meeting), do: :delete

  # The one failure of a create that is always of an event already there.
  defp change("create", :calendar_event_not_updatable, _meeting), do: :update

  defp change("create", _reason, meeting),
    do: if(CalendarEventMapping.recorded?(meeting), do: :update, else: nil)

  # The event that was to go, or its successor, is left over either way.
  defp change("replace", _reason, meeting),
    do: if(MeetingState.expects_calendar_event?(meeting), do: :update, else: :delete)

  defp change(_unknown, _reason, _meeting), do: nil

  # A calendar's own reason for refusing means nothing to its owner, unlike
  # that it refused.
  defp stated({:refused, _reason}), do: :refused
  defp stated(reason) when reason in [:forbidden, :conference_refused], do: :refused
  defp stated(reason), do: reason
end
