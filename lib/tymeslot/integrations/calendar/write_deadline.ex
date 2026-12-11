defmodule Tymeslot.Integrations.Calendar.WriteDeadline do
  @moduledoc """
  The most one attempt at a calendar write may spend on the calendar.

  `Tymeslot.Workers.CalendarEventWorker` runs each attempt's work (reading the
  meeting, refreshing the provider token, the provider call itself and
  recording the event it made) in a task stopped at this deadline, so nothing
  the attempt does outlasts it: by then the event's id is recorded, or the
  attempt never records one.

  `Tymeslot.Integrations.MeetingProvisioning.booking_event_video_fields/1`
  relies on that bound. Both read it on each call, so the two cannot drift
  apart when it is configured.
  """

  alias Tymeslot.AppEnv

  # Long enough for a slow CalDAV server. Read at runtime rather than compiled
  # in, so a test can lower it instead of waiting out the full deadline; one
  # read per job is not a hot path.
  @default_ms 90_000

  @doc """
  The deadline in milliseconds, from `config :tymeslot, :calendar_timeout_ms`.
  """
  @spec ms() :: pos_integer()
  def ms, do: AppEnv.get_env(:tymeslot, :calendar_timeout_ms, @default_ms)
end
