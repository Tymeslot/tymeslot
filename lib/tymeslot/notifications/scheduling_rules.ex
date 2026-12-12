defmodule Tymeslot.Notifications.SchedulingRules do
  @moduledoc """
  Determines reminder-email timing: whether a reminder is still worth
  scheduling given how far out the meeting is, the exact instant it should
  fire, and when a host is reminded of a booking request they have not
  answered. Reads the clock and the `:notifications` config; otherwise
  side-effect free.
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.Clock

  @doc """
  Calculates the scheduled time for a reminder email.
  """
  @spec calculate_reminder_time(DateTime.t(), pos_integer(), String.t()) :: DateTime.t()
  def calculate_reminder_time(meeting_start_time, value, unit) do
    seconds = reminder_interval_seconds(value, unit)
    DateTime.add(meeting_start_time, -seconds, :second)
  end

  @doc """
  Determines if a reminder should be scheduled based on meeting timing.
  """
  @spec should_schedule_reminder?(DateTime.t(), pos_integer(), String.t()) :: boolean()
  def should_schedule_reminder?(meeting_start_time, value, unit) do
    reminder_time = calculate_reminder_time(meeting_start_time, value, unit)
    DateTime.compare(reminder_time, DateTime.utc_now()) == :gt
  end

  @doc """
  When the host is reminded of a request they have not answered: halfway
  through its window, so a host who missed the first email still has as
  long again to act. Nil for a request with no deadline, or whose deadline
  is not after it was requested: there is nothing left to save. The single
  request's nudge (`Tymeslot.Notifications.Orchestrator`) and a series
  request's (`Tymeslot.BookingSeries.Notifications`) both use it.
  """
  @spec approval_nudge_at(%{atom() => term()}) :: DateTime.t() | nil
  def approval_nudge_at(%{approval_deadline_at: nil}), do: nil

  def approval_nudge_at(%{approval_deadline_at: %DateTime{} = deadline} = meeting) do
    requested_at = meeting.approval_requested_at || Clock.utc_now()
    seconds_remaining = DateTime.diff(deadline, requested_at)

    if seconds_remaining > 0,
      do: DateTime.add(requested_at, div(seconds_remaining, 2), :second)
  end

  # Private functions

  defp reminder_minutes do
    Keyword.get(AppEnv.get_env(:tymeslot, :notifications, []), :reminder_minutes, 30)
  end

  defp reminder_interval_seconds(value, unit) when is_integer(value) and value > 0 do
    multiplier =
      case unit do
        "minutes" -> 60
        "hours" -> 3600
        "days" -> 86_400
        _other -> 60
      end

    value * multiplier
  end

  defp reminder_interval_seconds(_value, _unit), do: reminder_minutes() * 60
end
