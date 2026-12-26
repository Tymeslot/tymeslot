defmodule Tymeslot.Integrations.Calendar.TimingChange do
  @moduledoc """
  How a provider event's timing differs from the meeting it carries, as one
  sync pass sees it.

  A moved start is for the host to look at (`:moved`). An end that moved
  alone is the host lengthening or shortening the meeting, which the meeting
  follows (`{:end_moved, end_time}`), but only when the host's calendar
  changed it: the end has to differ both from the meeting's and from the one
  the calendar showed when the two were last in step, at a sync or after a
  write of Tymeslot's own (`seen_calendar_end_time`). An end that differs from
  the meeting's but is the one the calendar has shown all along was already
  accepted, so it is no change.

  A meeting with no seen end yet (one that predates the record) takes
  whatever the calendar shows as its starting point: an end the host changed
  before meetings followed such changes is left as it is, rather than being
  written over the booking and announced to its attendees as if it had just
  happened.

  A start other than the meeting's that the calendar already showed when it
  was first read was accepted then (`accepted_calendar_start_time`), since
  nothing read the calendar when it moved. The event at that start, with the
  end the calendar showed then (`seen_calendar_end_time`), is no change
  (`:accepted`); a later move of either is a move for the host to look at,
  since the meeting cannot follow an end measured from a start it does not
  have.

  An all-day event carries no hours, so only its first day is compared, on
  the host's calendar: the meeting's UTC date is the day before for a
  morning meeting east of UTC.
  """

  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Meetings.MeetingSchema

  @type t :: :none | :accepted | :moved | {:end_moved, DateTime.t()}

  @spec classify(MeetingSchema.t(), CalendarEvent.t(), String.t() | nil) :: t()
  def classify(meeting, %CalendarEvent{all_day: true} = cal_event, host_zone) do
    meeting_day = meeting.start_time |> DateTime.shift_zone!(host_zone) |> DateTime.to_date()

    cond do
      cal_event.start_date == meeting_day -> :none
      accepted_day?(meeting.accepted_calendar_start_time, cal_event.start_date) -> :accepted
      true -> :moved
    end
  end

  # Timed event with no start_at — should not occur for valid timed events, treat as unchanged.
  def classify(_meeting, %CalendarEvent{start_at: nil}, _host_zone), do: :none

  def classify(meeting, %CalendarEvent{start_at: start_at, end_at: end_at}, _host_zone) do
    cond do
      not same_second?(meeting.start_time, start_at) ->
        moved_or_accepted(meeting, start_at, end_at)

      is_nil(end_at) or same_second?(meeting.end_time, end_at) ->
        :none

      not calendar_changed_end?(meeting.seen_calendar_end_time, end_at) ->
        :none

      true ->
        {:end_moved, DateTime.truncate(end_at, :second)}
    end
  end

  @doc """
  The start an event shows, for recording as the meeting's accepted calendar
  start: to the second for a timed event, the first day's midnight UTC for an
  all-day one (only its day is compared); nil for an event without a start.
  """
  @spec accepted_start(CalendarEvent.t()) :: DateTime.t() | nil
  def accepted_start(%CalendarEvent{all_day: true, start_date: %Date{} = day}),
    do: DateTime.new!(day, ~T[00:00:00], "Etc/UTC")

  def accepted_start(%CalendarEvent{all_day: false, start_at: %DateTime{} = start_at}),
    do: DateTime.truncate(start_at, :second)

  def accepted_start(%CalendarEvent{}), do: nil

  @doc """
  The end a timed provider event shows, to the second, for recording as the
  meeting's seen end; nil for an all-day event or one without an end.
  """
  @spec seen_end(CalendarEvent.t()) :: DateTime.t() | nil
  def seen_end(%CalendarEvent{
        all_day: false,
        start_at: %DateTime{},
        end_at: %DateTime{} = end_at
      }),
      do: DateTime.truncate(end_at, :second)

  def seen_end(%CalendarEvent{}), do: nil

  defp moved_or_accepted(
         %{accepted_calendar_start_time: %DateTime{} = accepted} = meeting,
         start_at,
         end_at
       ) do
    if same_second?(accepted, start_at) and
         (is_nil(end_at) or not calendar_changed_end?(meeting.seen_calendar_end_time, end_at)),
       do: :accepted,
       else: :moved
  end

  defp moved_or_accepted(_meeting, _start_at, _end_at), do: :moved

  defp accepted_day?(%DateTime{} = accepted, day), do: DateTime.to_date(accepted) == day
  defp accepted_day?(nil, _day), do: false

  defp calendar_changed_end?(nil, _end_at), do: false
  defp calendar_changed_end?(seen, end_at), do: not same_second?(seen, end_at)

  defp same_second?(a, b),
    do: DateTime.compare(DateTime.truncate(a, :second), DateTime.truncate(b, :second)) == :eq
end
