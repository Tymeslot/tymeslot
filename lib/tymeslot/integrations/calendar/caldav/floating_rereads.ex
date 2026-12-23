defmodule Tymeslot.Integrations.Calendar.CalDAV.FloatingRereads do
  @moduledoc """
  The events a sync finds at another time only because they are read on
  another clock.

  An event that names no zone is a wall clock, placed on the clock of the
  calendar's owner (`ICalNormaliser.FloatingTimes`). When the owner changes
  their timezone, or a row was cached before such events were placed there, the
  next full read has the event at another instant though nobody touched it. A
  booking linked to it must not be reported as moved, nor its guests told of a
  new end.
  """

  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.CalendarEventQueries

  @doc """
  The events of `calendar_events`, just read, whose cached row shows the same
  hours on the clock it was read on, but at another instant. To be called
  before the read is written over the rows.
  """
  @spec among(pos_integer(), [CalendarEvent.t()]) :: [CalendarEvent.t()]
  def among(integration_id, calendar_events) do
    floating = Enum.filter(calendar_events, &floating?/1)
    cached = CalendarEventQueries.floating_timings(integration_id, Enum.map(floating, & &1.uid))

    Enum.filter(floating, fn event ->
      row = cached[event.uid]
      row != nil and moved?(row, event) and hours(row) == hours(event)
    end)
  end

  defp floating?(%CalendarEvent{all_day: false, start_at: %DateTime{}, provider_metadata: raw}),
    do: raw[:floating] == true

  defp floating?(_event), do: false

  defp moved?(row, event), do: DateTime.compare(row.start_at, event.start_at) != :eq

  defp hours(%{start_at: start_at, end_at: end_at, timezone: timezone}),
    do: {wall_clock(start_at, timezone), wall_clock(end_at, timezone)}

  defp wall_clock(nil, _timezone), do: nil

  defp wall_clock(at, timezone) do
    case DateTime.shift_zone(at, timezone || "Etc/UTC") do
      {:ok, local} -> local |> DateTime.to_naive() |> NaiveDateTime.truncate(:second)
      {:error, _reason} -> nil
    end
  end
end
