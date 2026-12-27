defmodule Tymeslot.Workers.VideoSync.Persistence do
  @moduledoc """
  How long a `Tymeslot.Workers.VideoSyncWorker` job goes on after a failure.

  Most jobs may give up, since something else does their work later. A job
  that is all that knows of its room waits a day at a time instead, for up to
  two weeks: an outage of an afternoon would otherwise leave the room with the
  provider for good.

  So does the update of a booking's room that its provider did not answer:
  nothing would send it again, and the room would keep the old time. Its waits
  shorten as the meeting comes near, and end with it.
  """

  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Workers.SnoozePolicy
  alias Tymeslot.Workers.VideoSync.Discards
  alias Tymeslot.Workers.VideoSync.Target

  require Logger

  @day_seconds 86_400
  @shortest_wait_seconds 1_800

  @type ending :: {:error, term()} | {:discard, String.t()}
  @type wait :: {:snooze, pos_integer()}

  @doc """
  What `result`, which `reason` led to, comes to for `job`. One that would end
  it, a discard or the error of its last attempt, becomes a wait (`wait/4`)
  where nothing else would do the work.
  """
  @spec outlast(ending() | wait(), term(), String.t(), Target.t(), Oban.Job.t()) ::
          ending() | wait()
  def outlast({:snooze, _seconds} = snooze, _reason, _action, _target, _job), do: snooze

  def outlast({:error, _reason} = error, _why, _action, _target, %{attempt: attempt} = job)
      when attempt < job.max_attempts,
      do: error

  def outlast(ending, reason, action, target, job) do
    if redone_elsewhere?(target, job, :unanswered),
      do: ending,
      else: wait(target, action, reason, job)
  end

  @doc """
  Has `job` try again in a day, or sooner where its meeting is near, for a room
  that cannot be reached, for want of an integration or because its provider
  does not answer. Once the waits are spent, or the meeting is over, the job is
  discarded.
  """
  @spec wait(Target.t(), String.t(), term(), Oban.Job.t()) :: wait() | {:discard, String.t()}
  def wait(target, action, reason, job) do
    with {:ok, seconds} <- time_to_wait(target),
         {:snooze, _seconds} = snooze <- SnoozePolicy.wait_for_days(job, seconds) do
      Logger.warning(
        "Provider video room out of reach, trying again later",
        target.log ++
          [
            action: action,
            provider: target.provider,
            snooze_seconds: seconds,
            reason: LogFormat.reason(reason)
          ]
      )

      snooze
    else
      :over -> Discards.discard(:meeting_over)
      :exhausted -> Discards.unreachable(target, action, reason)
    end
  end

  # Half the time left to a meeting, so that a room is retried ever more often
  # as its meeting comes near.
  defp time_to_wait(%{kind: :meeting, record: meeting}) do
    now = Clock.utc_now()

    if DateTime.after?(meeting.end_time, now) do
      left = DateTime.diff(meeting.start_time, now)
      {:ok, left |> div(2) |> max(@shortest_wait_seconds) |> min(@day_seconds)}
    else
      :over
    end
  end

  defp time_to_wait(_target), do: {:ok, @day_seconds}

  @doc """
  Whether something else picks the work up when `job` gives up on it, because
  the provider `:refused` the integration or left it `:unanswered`.

  A booking's room is updated by `Tymeslot.Integrations.Video.Reconnect` once
  an integration that was refused is connected again. An outage flags nothing
  for reconnecting, so the update of a room whose provider did not answer is
  known to its job alone. A room left undeleted is found again by the nightly
  scans, as is a grid event's room that has outlived its event. A grid event's
  own update or delete, and a room no record holds, are known to their job
  alone.
  """
  @spec redone_elsewhere?(Target.t(), Oban.Job.t(), :refused | :unanswered) :: boolean()
  def redone_elsewhere?(%{kind: :meeting}, %{args: %{"action" => "update"}}, :unanswered),
    do: false

  def redone_elsewhere?(%{kind: :meeting}, _job, _cause), do: true

  def redone_elsewhere?(%{kind: :event_room}, %{args: %{"action" => action}}, _cause),
    do: action in ["expire", "orphan"]

  def redone_elsewhere?(%{kind: kind}, _job, _cause) when kind in [:released, :room], do: false
end
