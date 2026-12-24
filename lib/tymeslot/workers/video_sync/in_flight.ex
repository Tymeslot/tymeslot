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

  alias Tymeslot.Jobs
  alias Tymeslot.Workers.SnoozePolicy

  require Logger

  # Up to five waits, about a minute in all, which outlasts one request at its
  # timeouts. Measured in executions, so a job that has already retried or
  # snoozed waits less, and one behind a job that died with its node goes
  # ahead rather than waiting for the row to be cleaned up.
  @wait_seconds 10
  @wait_jitter_seconds 5
  @max_waits 6

  @doc """
  `{:snooze, seconds}` while an earlier job is writing to the room `job` is
  about, or `:go`.
  """
  @spec wait(Oban.Job.t()) :: {:snooze, pos_integer()} | :go
  def wait(%Oban.Job{id: id, attempted_at: %DateTime{}} = job) when is_integer(id) do
    with true <- Jobs.earlier_job_executing?(job.worker, same_room(job.args), job),
         {:snooze, seconds} = snooze <-
           SnoozePolicy.snooze_or_exhaust(SnoozePolicy.executions(job),
             max_snoozes: @max_waits,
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

  # The args every job for the room carries. A released room is no longer the
  # one its meeting holds, so its id names it, as it does a room no record
  # holds.
  defp same_room(%{"event_room_id" => id}), do: %{"event_room_id" => id}
  defp same_room(%{"room_id" => id}), do: %{"room_id" => id}
  defp same_room(%{"meeting_id" => id}), do: %{"meeting_id" => id}
end
