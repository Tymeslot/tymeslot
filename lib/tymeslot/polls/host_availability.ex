defmodule Tymeslot.Polls.HostAvailability do
  @moduledoc """
  When a poll's host is free, for the week the create form shows them while
  they choose candidate times.

  Two layers, both as UTC `{from, to}` intervals:

    * `busy`: events in the host's connected calendars that block bookings,
      the bookings they are shown, and their time off, read as the published
      free/busy feed reads them but from the event cache alone
      (`Tymeslot.FreeBusy.busy_intervals/3`), so paging through weeks stays
      quick;
    * `hours`: the open hours of their default schedule as the booking page
      reads them (`BusinessHours.owner_windows/4`: changed and closed dates
      and extra times included), breaks taken out, or nil for a host without
      a schedule, who then has no hours to be outside of.

  Like `Tymeslot.Polls.SlotHealth`, this is a hint only. A host may propose
  any time. Confirmation refuses a clash with a Tymeslot meeting or time off,
  but not with an event on a connected calendar.
  """

  alias Tymeslot.Availability.{BusinessHours, Calculate, Intervals, Schedules}
  alias Tymeslot.FreeBusy
  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.ProfileSchema

  @type t :: %{busy: [Intervals.t()], hours: [Intervals.t()] | nil}
  @type status :: :free | :busy | :outside_hours

  @doc """
  `user_id`'s busy time and open hours between `window_start` and
  `window_end`. A user without a profile is free throughout.
  """
  @spec for_window(integer(), DateTime.t(), DateTime.t()) :: t()
  def for_window(user_id, %DateTime{} = window_start, %DateTime{} = window_end) do
    case Profiles.get_profile(user_id) do
      nil ->
        %{busy: [], hours: nil}

      profile ->
        bounds = {window_start, window_end}

        %{
          busy:
            profile
            |> FreeBusy.busy_intervals(window_start, window_end)
            |> Intervals.merge()
            |> Intervals.clip(bounds)
            |> Enum.map(&to_utc/1),
          hours: open_hours(profile, bounds)
        }
    end
  end

  @doc """
  How a meeting `minutes` long starting at `start_time` sits against
  `availability`: `:busy` when any of it overlaps busy time, `:outside_hours`
  when it is clear but not wholly inside the open hours, `:free` otherwise.
  The whole meeting is measured, not only its start, as `SlotHealth` does.
  """
  @spec status(t(), DateTime.t(), pos_integer()) :: status()
  def status(%{busy: busy, hours: hours}, %DateTime{} = start_time, minutes)
      when is_integer(minutes) and minutes > 0 do
    end_time = DateTime.add(start_time, minutes, :minute)

    cond do
      Enum.any?(busy, &overlaps?(&1, start_time, end_time)) -> :busy
      hours == nil or Intervals.covers?(hours, start_time, end_time) -> :free
      true -> :outside_hours
    end
  end

  defp overlaps?({from, to}, start_time, end_time),
    do: DateTime.before?(from, end_time) and DateTime.after?(to, start_time)

  defp open_hours(%ProfileSchema{} = profile, {window_start, window_end} = bounds) do
    case Schedules.get_default(profile.id) do
      nil ->
        nil

      schedule ->
        timezone = Profiles.timezone(profile)

        # A day before the window: an overnight window opening then can
        # reach into it.
        first = window_start |> local_date(timezone) |> Date.add(-1)
        last = local_date(window_end, timezone)

        # Read once for all the dates. Time off is in the busy layer, so its
        # rows are not loaded again here.
        config = Calculate.prefetch_schedule_data(%{time_off: []}, schedule.id, first, last)

        first
        |> Date.range(last)
        |> BusinessHours.owner_windows(schedule.id, timezone, config)
        |> Enum.flat_map(&Intervals.subtract([{&1.start_dt, &1.end_dt}], &1.breaks))
        |> Intervals.merge()
        |> Intervals.clip(bounds)
        |> Enum.map(&to_utc/1)
    end
  end

  defp to_utc({from, to}), do: {utc(from), utc(to)}

  defp utc(datetime),
    do: datetime |> DateTime.shift_zone!("Etc/UTC") |> DateTime.truncate(:second)

  defp local_date(datetime, timezone) do
    case DateTime.shift_zone(datetime, timezone) do
      {:ok, local} -> DateTime.to_date(local)
      {:error, _reason} -> DateTime.to_date(datetime)
    end
  end
end
