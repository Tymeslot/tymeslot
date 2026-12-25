defmodule Tymeslot.Workers.VideoSync.Persistence do
  @moduledoc """
  How long a `Tymeslot.Workers.VideoSyncWorker` job goes on after a failure.

  Most jobs may give up, since something else does their work later. A job
  that is all that knows of its room waits a day at a time instead, for up to
  two weeks: an outage of an afternoon would otherwise leave the room with the
  provider for good.
  """

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Workers.SnoozePolicy
  alias Tymeslot.Workers.VideoSync.Discards
  alias Tymeslot.Workers.VideoSync.Target

  require Logger

  @type ending :: {:error, term()} | {:discard, String.t()}
  @type wait :: {:snooze, pos_integer()}

  @doc """
  What `result`, which `reason` led to, comes to for `job`. One that would end
  it, a discard or the error of its last attempt, becomes a wait of a day where
  nothing else would do the work.
  """
  @spec outlast(ending() | wait(), term(), String.t(), Target.t(), Oban.Job.t()) ::
          ending() | wait()
  def outlast({:snooze, _seconds} = snooze, _reason, _action, _target, _job), do: snooze

  def outlast({:error, _reason} = error, _why, _action, _target, %{attempt: attempt} = job)
      when attempt < job.max_attempts,
      do: error

  def outlast(ending, reason, action, target, job) do
    if redone_elsewhere?(target, job),
      do: ending,
      else: wait_a_day(target, action, reason, job)
  end

  @doc """
  Has `job` try again in a day, for a room that cannot be reached, for want of
  an integration or because its provider does not answer. Once the waits are
  spent the job is discarded.
  """
  @spec wait_a_day(Target.t(), String.t(), term(), Oban.Job.t()) ::
          wait() | {:discard, String.t()}
  def wait_a_day(target, action, reason, job) do
    case SnoozePolicy.wait_for_days(job) do
      {:snooze, _seconds} = snooze ->
        Logger.warning(
          "Provider video room out of reach, trying again in a day",
          target.log ++
            [action: action, provider: target.provider, reason: LogFormat.reason(reason)]
        )

        snooze

      :exhausted ->
        Discards.unreachable(target, action, reason)
    end
  end

  @doc """
  Whether something else picks the work up when `job` gives up on it.

  A booking's room is updated by `Tymeslot.Integrations.Video.Reconnect` once
  its integration is connected again. That covers an integration that was
  disconnected or refused, and not a provider that did not answer. One left
  undeleted is found again by the
  nightly scans, as is a grid event's room that has outlived its event. A
  grid event's own update or delete, and a room no record holds, are known
  to their job alone.
  """
  @spec redone_elsewhere?(Target.t(), Oban.Job.t()) :: boolean()
  def redone_elsewhere?(%{kind: :meeting}, _job), do: true

  def redone_elsewhere?(%{kind: :event_room}, %{args: %{"action" => action}}),
    do: action in ["expire", "orphan"]

  def redone_elsewhere?(%{kind: kind}, _job) when kind in [:released, :room], do: false
end
