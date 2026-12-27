defmodule Tymeslot.Polls.SlotHealth do
  @moduledoc """
  What stands in the way of a poll's candidate slots: the host's other Tymeslot
  bookings, and the events on their connected calendars.

  Powers the host's results view and the create form's warnings.

  A slot another live booking holds is `:taken`, or `:held` when every booking
  on it still waits for its payment or for its booker to verify their address,
  and so may give the time up again shortly. Confirmation
  (`Tymeslot.Meetings.Scheduling.create_meeting_with_conflict_check/2`) refuses
  such a slot, weighing the same meetings without buffers, so these two win over
  whatever the calendar says: a confirmed booking is often an event on it too.

  Any other slot is `:ok` or `:conflict` depending on whether it overlaps a
  blocking calendar event, or `:unknown` when the calendar could not be read.
  That answer is a hint only, and blocks nothing: a host may book over an event
  on purpose. It is also the only check of the connected calendars, which
  confirmation does not read. An unread calendar is therefore never reported as
  `:ok`: the host has to be told that nothing was checked.
  """

  alias Tymeslot.Availability.Bookability
  alias Tymeslot.Availability.Events
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.Events, as: CalendarEvents
  alias Tymeslot.Meetings.MeetingConflictQueries
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Profiles
  alias Tymeslot.Utils.TimeRange

  require Logger

  @task_supervisor Tymeslot.TaskSupervisor

  @type slot_status :: :ok | :conflict | :unknown | :taken | :held

  @doc "Whether another booking holds a slot of this status, so that confirming it is refused."
  @spec booked?(slot_status() | nil) :: boolean()
  def booked?(status), do: status in [:taken, :held]

  @doc """
  Returns a `%{slot_id => slot_status()}` map for every slot in the poll.

  The poll's `time_slots` association must be loaded. A poll with no slots
  returns an empty map.
  """
  @spec check(map()) :: %{binary() => slot_status()}
  def check(%{time_slots: []}), do: %{}

  def check(%{time_slots: slots} = poll) when is_list(slots),
    do: Map.merge(calendar_health(poll), booked(poll))

  @spec calendar_health(map()) :: %{binary() => slot_status()}
  defp calendar_health(%{time_slots: slots} = poll) do
    dates = slots |> slot_range() |> fetch_dates()

    case fetch_events(poll.user_id, dates) do
      {:ok, events} ->
        busy = busy_intervals(events, poll.user_id, dates)
        Map.new(slots, &{&1.id, slot_status(&1, busy)})

      {:error, reason} ->
        Logger.warning("Poll slot-health calendar fetch failed; no time could be checked",
          poll_id: poll.id,
          reason: LogFormat.reason(reason)
        )

        all_unknown(slots)
    end
  end

  @doc """
  `check/1`, giving the calendar at most `timeout` milliseconds. A calendar
  check that runs longer, or crashes, is abandoned and answers `:unknown`, like
  a failed fetch; a slot another booking holds is reported all the same.

  Runs the calendar check in a supervised task, so the caller is not linked to
  it.
  """
  @spec check_within(map(), timeout()) :: %{binary() => slot_status()}
  def check_within(%{time_slots: []}, _timeout), do: %{}

  def check_within(poll, timeout) do
    booked = booked(poll)
    task = Tasks.async_nolink(@task_supervisor, fn -> calendar_health(poll) end)

    calendar =
      case Task.yield(task, timeout) || Task.shutdown(task) do
        {:ok, health} -> health
        _timeout_or_crash -> all_unknown(poll.time_slots)
      end

    Map.merge(calendar, booked)
  end

  @doc """
  The slots of the poll other live bookings hold, and only those, each with its
  status. Reads no calendar.
  """
  @spec booked(map()) :: %{binary() => :taken | :held}
  def booked(%{time_slots: []}), do: %{}

  def booked(%{time_slots: slots, user_id: user_id}) do
    {from, to} = slot_range(slots)
    meetings = MeetingConflictQueries.list_live_in_window(user_id, from, to, nil)

    for slot <- slots, status = booked_status(slot, meetings), into: %{}, do: {slot.id, status}
  end

  defp booked_status(slot, meetings) do
    case Enum.filter(meetings, &overlaps?(slot, [&1])) do
      [] -> nil
      on_slot -> if Enum.all?(on_slot, &unsettled?/1), do: :held, else: :taken
    end
  end

  defp unsettled?(meeting),
    do: MeetingState.awaiting_payment?(meeting) or MeetingState.awaiting_verification?(meeting)

  @spec all_unknown([map()]) :: %{binary() => slot_status()}
  defp all_unknown(slots), do: Map.new(slots, &{&1.id, :unknown})

  # Padded by a day each side: an all-day event blocks the host's local day,
  # which can sit in the UTC day before or after a slot's, and a provider asked
  # only about the slots' UTC days would not return it.
  @spec fetch_dates({DateTime.t(), DateTime.t()}) :: {Date.t(), Date.t()}
  defp fetch_dates({range_start, range_end}) do
    {
      range_start |> DateTime.to_date() |> Date.add(-1),
      range_end |> DateTime.to_date() |> Date.add(1)
    }
  end

  @spec fetch_events(integer(), {Date.t(), Date.t()}) :: {:ok, list()} | {:error, term()}
  defp fetch_events(user_id, {first, last}),
    do: CalendarEvents.get_events_for_range_fresh(user_id, first, last)

  @spec slot_range([map()]) :: {DateTime.t(), DateTime.t()}
  defp slot_range(slots) do
    {
      slots |> Enum.map(& &1.start_time) |> Enum.min(DateTime),
      slots |> Enum.map(& &1.end_time) |> Enum.max(DateTime)
    }
  end

  # All-day events arrive as bare dates; they block the host's local day, the
  # same stretch the booking page and the booking submit block. Which events
  # block is the booking page's rule too: the organiser's "Treat as" choices
  # (`Bookability.apply_to_busy/3`), then `CalendarEvent.blocking?/1`.
  @spec busy_intervals(list(), integer(), {Date.t(), Date.t()}) :: [map()]
  defp busy_intervals(events, user_id, dates) do
    events
    |> Bookability.apply_to_busy(user_id, dates)
    |> Enum.filter(&CalendarEvent.blocking?/1)
    |> Events.convert_events_to_timezone(Profiles.get_user_timezone(user_id), "Etc/UTC")
  end

  @spec slot_status(map(), [map()]) :: :ok | :conflict
  defp slot_status(slot, blocking_events) do
    if overlaps?(slot, blocking_events), do: :conflict, else: :ok
  end

  defp overlaps?(slot, events),
    do: TimeRange.has_conflict_with_events?(slot.start_time, slot.end_time, events)
end
