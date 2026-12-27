defmodule Tymeslot.Workers.VideoSync.InFlight do
  @moduledoc """
  Holds a `Tymeslot.Workers.VideoSyncWorker` job back while an earlier one is
  still writing to the same room.

  A job reads the times it sends as it starts, so a change made while one is
  running needs a job of its own, which `VideoSyncWorker`'s uniqueness lets in.
  Run side by side, the two requests could reach the provider in either order,
  and the older times could be the ones that stay. A job that starts after the
  other has finished reads the room again and writes what stands then.

  Only a job that *started* earlier is waited for, so of any two exactly one
  waits (`Tymeslot.Jobs.earlier_job_executing?/3`).
  """

  alias Tymeslot.Infrastructure.HTTPClient
  alias Tymeslot.Integrations.Video.Providers.TeamsProvider.MovedEvent
  alias Tymeslot.Jobs
  alias Tymeslot.Workers.SnoozePolicy

  require Logger

  @wait_seconds 10
  @wait_jitter_seconds 5

  @doc """
  `{:snooze, seconds}` while an earlier job is writing to the room `job` is
  about, or `:go`.
  """
  @spec wait(Oban.Job.t()) :: {:snooze, pos_integer()} | :go
  def wait(%Oban.Job{id: id, attempted_at: %DateTime{}} = job) when is_integer(id) do
    with true <- Jobs.earlier_job_executing?(job.worker, same_room(job.args), job),
         {:snooze, seconds} = snooze <-
           SnoozePolicy.wait_in_line(job,
             max_snoozes: max_waits() + 1,
             base_seconds: @wait_seconds,
             jitter_seconds: @wait_jitter_seconds
           ) do
      Logger.info("Another sync of this video room is in flight, waiting",
        snooze_seconds: seconds
      )

      snooze
    else
      _none_or_exhausted -> :go
    end
  end

  # A job that was never inserted (`Oban.Testing.perform_job/3`) has no queue to
  # be behind.
  def wait(%Oban.Job{}), do: :go

  @doc """
  How many times a job waits: for as long as the slowest change can take at
  its requests' timeouts. A job still behind another after that is behind one
  that died with its node, and goes ahead rather than wait for the row to be
  cleaned up.
  """
  @spec max_waits() :: pos_integer()
  def max_waits, do: ceil(longest_change_ms() / 1000 / @wait_seconds)

  # The slowest changes: Zoom refreshes an expired token, is refused all the
  # same, refreshes once more and writes again; Teams refreshes once, does not
  # find its event, looks for it and writes again.
  defp longest_change_ms do
    2 * HTTPClient.request_budget_ms(:post) +
      2 * max(HTTPClient.request_budget_ms(:patch), HTTPClient.request_budget_ms(:delete)) +
      MovedEvent.budget_ms()
  end

  # The args every job for the room carries. A released room is no longer the
  # one its meeting holds, so its id names it, as it does a room no record
  # holds.
  defp same_room(%{"event_room_id" => id}), do: %{"event_room_id" => id}
  defp same_room(%{"room_id" => id}), do: %{"room_id" => id}
  defp same_room(%{"meeting_id" => id}), do: %{"meeting_id" => id}
end
