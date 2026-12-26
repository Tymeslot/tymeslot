defmodule Tymeslot.Meetings.CalendarChangeFailure do
  @moduledoc """
  Tells a meeting's owner that their calendar is out of step with it, once
  `Tymeslot.Workers.CalendarEventWorker` has given up on a change to its event:
  a booking that moved may still show its earlier time there, one that was
  cancelled may still block its time, and one whose event was replaced may show
  twice.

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
  What the calendar was to be told: that the event is now as the booking is,
  that there is none, or, once it has the booking's new event (`:replaced`),
  that the old one is gone.
  """
  @type change :: :update | :delete | :replaced

  # A connection newly flagged for a refused write sends its owner an email of
  # its own; one flagged before does not, and its refusal is `:access_refused`
  # (`Calendar.Management.settle_refused_write/2`).
  @told_otherwise [:unauthorized, :meeting_not_found]

  @doc """
  Emails the owner that a job with `args` was given up on for `reason`, unless
  they are told in another way, have no calendar to write to, or the change no
  longer matters (`outstanding?/2`).
  """
  @spec report(map(), term()) :: :ok
  def report(%{"meeting_id" => meeting_id} = args, reason) do
    with false <- reason in @told_otherwise or CalendarEvents.no_calendar_error?(reason),
         {:ok, meeting} <- MeetingQueries.get_meeting(meeting_id),
         change when change in [:update, :delete, :replaced] <- change(args, reason, meeting),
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

  defp change(%{"action" => "update"}, _reason, _meeting), do: :update
  defp change(%{"action" => "delete"}, _reason, _meeting), do: :delete

  # The one failure of a create that is always of an event already there.
  defp change(%{"action" => "create"}, :calendar_event_not_updatable, _meeting), do: :update

  defp change(%{"action" => "create"}, _reason, meeting),
    do: if(CalendarEventMapping.recorded?(meeting), do: :update, else: nil)

  # The meeting stays on the event to be replaced until the new one is written
  # (`Tymeslot.Meetings.CalendarEventReplacement`); from then on only the old
  # one is still to go.
  defp change(%{"action" => "replace", "event_id" => replaced}, _reason, meeting) do
    cond do
      not MeetingState.expects_calendar_event?(meeting) -> :delete
      meeting.provider_event_id == replaced -> :update
      true -> :replaced
    end
  end

  defp change(_unknown, _reason, _meeting), do: nil

  # A calendar's own reason for refusing means nothing to its owner, unlike
  # that it refused.
  defp stated({:refused, _reason}), do: :refused
  defp stated(reason) when reason in [:forbidden, :conference_refused], do: :refused
  defp stated(reason), do: reason
end
