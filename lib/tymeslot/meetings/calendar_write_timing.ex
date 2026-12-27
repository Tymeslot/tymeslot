defmodule Tymeslot.Meetings.CalendarWriteTiming do
  @moduledoc """
  Which time a write that has waited gives a meeting's calendar event.

  Every write of the event carries its full time, whatever it was asked for. One
  that waited for its calendar, for hours perhaps, may find that the host has
  moved the event there meanwhile. So the event is read first, and its time
  compared with the one the calendar is known to have had:

    * it is the same: the booking is written as it stands;
    * the host moved it, and the booking's own time has not changed since: the
      event keeps the host's time, the rest is written, and the move is acted on
      as one a sync finds;
    * the host moved it, and the booking was given a new time too: the booking's
      time is written, since its attendees have been told of it, and the host is
      told.

  The booking's own time is no measure of a move: after a reschedule the event
  differs from it until this very write. Nor is the cached event, which a sync
  may have replaced with the host's by now. What the calendar had is kept on the
  meeting: the end it showed when it was last in step (`seen_calendar_end_time`),
  which `written/3` keeps up with Tymeslot's own writes, and a start other than
  the meeting's accepted at the calendar's first read
  (`accepted_calendar_start_time`). See
  `Tymeslot.Integrations.Calendar.TimingChange`, which measures a sync by them.
  """

  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.Events, as: CalendarEvents
  alias Tymeslot.Integrations.Calendar.Shared.CancellationCheck
  alias Tymeslot.Integrations.Calendar.TimingChange
  alias Tymeslot.Meetings.ExternalCalendarChanges
  alias Tymeslot.Meetings.MeetingCalendarQueries
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Profiles

  require Logger

  @typedoc """
  Whose time the write carries: the booking's (`:booked`), the booking's over
  one the host gave the event (`:overruled`), or the host's, as the event read
  has it (`{:kept, event}`).
  """
  @type outcome :: :booked | :overruled | {:kept, CalendarEvent.t()}

  @doc """
  `event_data`, about to be written to the event of `meeting`, with the time it
  is to carry. The event is read only for a write that has `waited?`.

  A read that fails for the moment is the write's own failure, to be waited out
  the same way. After one that would fail every time, and for an event that is
  not there, the booking is written unread: its time matters more than a move
  nothing can tell of, and the write settles a missing event itself.
  """
  @spec settle(MeetingSchema.t(), map(), boolean()) :: {:ok, map(), outcome()} | {:error, term()}
  def settle(_meeting, event_data, false), do: {:ok, event_data, :booked}

  def settle(meeting, event_data, true) do
    ref = Map.take(event_data, [:provider_event_id])
    settle_read(meeting, event_data, CalendarEvents.fetch_event(ref, meeting))
  end

  @doc """
  `settle/3` for a caller that has read the event itself, with the answer it got
  (`Tymeslot.Integrations.Calendar.Events.fetch_event/2`).
  """
  @spec settle_read(MeetingSchema.t(), map(), {:ok, [CalendarEvent.t()]} | {:error, term()}) ::
          {:ok, map(), outcome()} | {:error, term()}
  def settle_read(meeting, event_data, {:ok, events}) do
    case Enum.find(events, &booking_event?/1) do
      nil -> {:ok, event_data, :booked}
      event -> meeting |> judge(event) |> log(meeting) |> timed(event_data, event)
    end
  end

  def settle_read(_meeting, event_data, {:error, reason}) do
    if CancellationCheck.passing_failure?(reason),
      do: {:error, reason},
      else: {:ok, event_data, :booked}
  end

  # A series the host made of the event is the booking's as a whole; none of its
  # occurrences is.
  defp booking_event?(%{recurrence_id: nil, recurring_event_id: nil} = event),
    do: times(event) != nil

  defp booking_event?(_occurrence), do: false

  defp timed(:kept, event_data, event) do
    {start_time, end_time} = times(event)
    {:ok, %{event_data | start_time: start_time, end_time: end_time}, {:kept, event}}
  end

  defp timed(outcome, event_data, _event), do: {:ok, event_data, outcome}

  defp times(%{all_day: true, start_date: %Date{} = first, end_date: %Date{} = last}),
    do: {first, last}

  defp times(%{all_day: false, start_at: %DateTime{} = start_at, end_at: %DateTime{} = end_at}),
    do: {to_utc(start_at), to_utc(end_at)}

  defp times(_incomplete), do: nil

  defp to_utc(time), do: time |> DateTime.shift_zone!("Etc/UTC") |> DateTime.truncate(:second)

  defp judge(meeting, event) do
    cond do
      times(event) == {meeting.start_time, meeting.end_time} -> :booked
      # A meeting from before the end was kept, or a session its host gave
      # another length (`SessionMove`): a move cannot be told.
      is_nil(meeting.seen_calendar_end_time) -> :booked
      where_last_known?(meeting, times(event)) -> :booked
      rescheduled?(meeting) -> :overruled
      true -> :kept
    end
  end

  # Only the end is known where the calendar had the meeting's own time. A
  # reschedule keeps the meeting's length, and a change of length forgets that
  # end, so an event that ends then and is as long as the meeting has not been
  # touched.
  defp where_last_known?(
         %{accepted_calendar_start_time: %DateTime{} = accepted},
         {%Date{} = day, _last}
       ),
       do: DateTime.to_date(accepted) == day

  defp where_last_known?(_meeting, {%Date{}, _last}), do: false

  defp where_last_known?(meeting, {start_time, end_time}) do
    accepted = meeting.accepted_calendar_start_time

    end_time == meeting.seen_calendar_end_time and
      if accepted,
        do: start_time == accepted,
        else:
          start_time == meeting.start_time or
            DateTime.diff(end_time, start_time) ==
              DateTime.diff(meeting.end_time, meeting.start_time)
  end

  # A new time clears an accepted start (`MeetingRules`).
  defp rescheduled?(%{accepted_calendar_start_time: %DateTime{}}), do: false
  defp rescheduled?(meeting), do: meeting.end_time != meeting.seen_calendar_end_time

  defp log(:booked, _meeting), do: :booked

  defp log(outcome, meeting) do
    Logger.info("The host moved the event while a write to it waited",
      meeting_id: meeting.id,
      outcome: outcome
    )

    outcome
  end

  @doc """
  What follows once `event_data` has been written to the event of `meeting`, as
  it was read before the write, with the `outcome` `settle/3` gave.
  """
  @spec written(MeetingSchema.t(), map(), outcome()) :: :ok
  def written(meeting, _event_data, {:kept, event}) do
    # A booking given another time since then has a write of its own to come.
    with {:ok, current} <- MeetingQueries.get_meeting(meeting.id),
         true <- same_time?(current, meeting),
         do: follow_host(current, event)

    :ok
  end

  def written(meeting, event_data, outcome) do
    :ok = MeetingCalendarQueries.put_written_end(meeting, event_data.end_time)

    # The booking and its event agree again, so nothing is flagged on it.
    if outcome == :overruled,
      do: EmailScheduler.schedule_external_booking_change(meeting.id, :modified)

    :ok
  end

  defp same_time?(current, meeting),
    do: {current.start_time, current.end_time} == {meeting.start_time, meeting.end_time}

  # As `SyncReconciliation` acts on an event a sync has read. A failure is logged
  # there, and the next sync sees the difference again.
  defp follow_host(meeting, event) do
    host_zone = if event.all_day, do: Profiles.get_user_timezone(meeting.organizer_user_id)

    case TimingChange.classify(meeting, event, host_zone) do
      :moved -> ExternalCalendarChanges.apply_kept_move(meeting)
      {:end_moved, end_time} -> ExternalCalendarChanges.apply_end_change(meeting, end_time)
      _accepted_or_the_same_day -> :ok
    end
  end
end
