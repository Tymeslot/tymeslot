defmodule Tymeslot.Workers.SnoozePolicy do
  @moduledoc """
  Bounds a worker's "not our fault yet, wait it out" snooze loop (an open
  circuit breaker, a rate limit) so a permanently failing dependency cannot
  snooze a job forever.

  A snooze loop cannot be bounded by Oban's own `max_attempts`, and the reason
  differs by version. Up to Oban 2.23 `{:snooze, n}` incremented `max_attempts`
  while `attempt` kept its ordinary once-per-execution increment, so a job's
  `attempt >= max_attempts` safety valve never fired: `max_attempts` grew to
  match. From 2.24 it is the other way round — `attempt` is rolled back and
  `max_attempts` preserved — so `attempt` never climbs to meet it either.
  Either way the job snoozes forever unless the worker keeps the count itself.

  `executions/1` is that count, and it is what every snooze bound here is
  measured against, bar three waits: on the operator (`wait_for_operator/2`),
  which run to a day and a half, a day at a time (`wait_for_days/2`), which
  run to two weeks, and behind another job (`wait_in_line/2`). Each is counted
  apart, in the job's `meta`, so it uses up none of the patience meant for a
  server that is down, nor the other way round.

  Public infrastructure: a worker in another application built on Tymeslot
  may call it to bound its own snooze loop the same way.
  """

  alias Tymeslot.Infrastructure.Logging.LogFormat

  require Logger

  @max_operator_waits 11
  @operator_waits_key "operator_waits"

  @max_day_waits 14
  @day_wait_seconds 86_400
  @day_waits_key "day_waits"

  @in_line_waits_key "in_line_waits"

  @typedoc "What a caller should do with an execution: keep waiting, or stop."
  @type outcome :: {:snooze, pos_integer()} | :exhausted

  @doc """
  How many times Oban has handed `job` to `perform/1`: genuine attempts and
  snoozes alike, but not the runs that ended in a wait for the operator
  (`wait_for_operator/2`), of a day (`wait_for_days/2`) or behind another job
  (`wait_in_line/2`).

  This, not `job.attempt`, is what a snooze loop must measure itself against.
  It is deliberately the same number on either side of Oban 2.24: before it,
  `attempt` already counted snoozes and `meta["snoozed"]` was absent; after it,
  the snoozes moved out of `attempt` and into `meta["snoozed"]`, and the two
  halves add back up. A worker bounded by this behaves identically across the
  bump.
  """
  @spec executions(Oban.Job.t()) :: pos_integer()
  def executions(%Oban.Job{attempt: attempt, meta: meta}) when is_integer(attempt),
    do:
      max(
        1,
        attempt + count(meta, "snoozed") - count(meta, @operator_waits_key) -
          count(meta, @day_waits_key) - count(meta, @in_line_waits_key)
      )

  # Oban writes an integer, but `meta` is a JSONB map a caller may also set, so
  # an unusable value counts as none rather than crashing the job. The floor
  # above keeps a run counted whose predecessor recorded a wait and then died
  # before it became a snooze.
  defp count(meta, key) do
    case meta do
      %{^key => count} when is_integer(count) and count > 0 -> count
      _none -> 0
    end
  end

  @doc """
  Returns `{:snooze, seconds}` while `executions` is under the `:max_snoozes`
  budget, and `:exhausted` once it is spent. The caller decides what
  "exhausted" means for it — discard loudly, or fall through to a
  give-up-and-purge path that already exists for genuine failures.

  `executions` comes from `executions/1`; passing `job.attempt` directly is the
  bug this module exists to prevent.

  Options:

    * `:max_snoozes` (required) — the execution count at which to stop snoozing.
    * `:base_seconds` (required) — the snooze length before jitter, typically
      a circuit breaker's recovery window or a rate limit's backoff step.
    * `:jitter_seconds` — an upper bound for random extra seconds added to
      `base_seconds`, so a queue full of jobs snoozed during the same outage
      doesn't all wake in the same second. Defaults to `0` (no jitter).
  """
  @spec snooze_or_exhaust(pos_integer(), keyword()) :: outcome()
  def snooze_or_exhaust(executions, opts) when is_integer(executions) and executions > 0 do
    max_snoozes = Keyword.fetch!(opts, :max_snoozes)

    if executions >= max_snoozes do
      :exhausted
    else
      base_seconds = Keyword.fetch!(opts, :base_seconds)
      jitter_seconds = Keyword.get(opts, :jitter_seconds, 0)
      {:snooze, base_seconds + jitter(jitter_seconds)}
    end
  end

  @doc """
  A wait on the operator rather than on a server: the provider refuses this
  deployment's own OAuth app (`BreakerOutcome.client_rejected?/1`) until
  somebody replaces its secret.

  The waits double from five minutes to six hours and add up to about a day
  and a half, so work queued meanwhile is done by itself once the app is
  fixed, without asking the provider every few minutes until then.

  Each wait is recorded on `job`, whose other waits do not count here, so
  return the snooze as the job's result. One that cannot be recorded could not
  be bounded, and is `:exhausted`; so is one of a job that is not stored, and
  one `time_for?` refuses, given its length in seconds.
  """
  @spec wait_for_operator(Oban.Job.t(), (pos_integer() -> boolean())) :: outcome()
  def wait_for_operator(%Oban.Job{meta: meta} = job, time_for? \\ fn _seconds -> true end) do
    wait = count(meta, @operator_waits_key) + 1

    outcome =
      snooze_or_exhaust(wait,
        max_snoozes: @max_operator_waits + 1,
        base_seconds: min(300 * 2 ** (wait - 1), 21_600),
        jitter_seconds: 60
      )

    with {:snooze, seconds} <- outcome,
         true <- time_for?.(seconds) do
      record_wait(outcome, job, @operator_waits_key, wait)
    else
      _spent_or_no_time -> :exhausted
    end
  end

  @doc """
  A wait for work nothing would do again if the job gave up, while the
  provider cannot be reached: until its owner reconnects the integration, or
  through an outage longer than the job's retries. A day at a time, for two
  weeks, or `seconds` at a time where the work cannot wait a day.

  Counted and recorded on `job` as `wait_for_operator/2` does, with the same
  consequences: return the snooze as the job's result, and a job that is not
  stored is `:exhausted`.
  """
  @spec wait_for_days(Oban.Job.t(), pos_integer()) :: outcome()
  def wait_for_days(%Oban.Job{meta: meta} = job, seconds \\ @day_wait_seconds) do
    wait = count(meta, @day_waits_key) + 1

    [max_snoozes: @max_day_waits + 1, base_seconds: seconds]
    |> then(&snooze_or_exhaust(wait, &1))
    |> record_wait(job, @day_waits_key, wait)
  end

  @doc """
  A wait behind another job that is still at work on the same thing. Takes
  `snooze_or_exhaust/2`'s options; counted and recorded on `job` as
  `wait_for_operator/2` does, with the same consequences.
  """
  @spec wait_in_line(Oban.Job.t(), keyword()) :: outcome()
  def wait_in_line(%Oban.Job{meta: meta} = job, opts) do
    wait = count(meta, @in_line_waits_key) + 1

    wait
    |> snooze_or_exhaust(opts)
    |> record_wait(job, @in_line_waits_key, wait)
  end

  defp record_wait(:exhausted, _job, _key, _wait), do: :exhausted

  defp record_wait({:snooze, _seconds} = snooze, job, key, wait) do
    case Oban.update_job(job, &%{meta: Map.put(&1.meta, key, wait)}) do
      {:ok, _job} ->
        snooze

      {:error, reason} ->
        Logger.warning("Failed to record a wait",
          job_id: job.id,
          wait: key,
          reason: LogFormat.reason(reason)
        )

        :exhausted
    end
  end

  @doc """
  Bounds a `perform/1` result that may be a snooze: `{:snooze, seconds}`
  passes through while the job's executions are under `:max_snoozes`, and
  becomes `{:error, reason}` once they reach it, so the job fails, retries on
  Oban's ordinary backoff and in the end exhausts, alerting like any other
  persistent failure. Any other result passes through unchanged.

  For workers whose several "wait it out" verdicts (an open breaker, a rate
  limit, an unresponsive server) each pick their own snooze length: the
  lengths stay theirs, and the bound is applied once to the result.

  Options:
    * `:max_snoozes` (required) — the execution count at which to stop.
    * `:reason` (required) — the error the exhausted snooze becomes.
  """
  @spec bound(result, Oban.Job.t(), keyword()) :: result | {:error, term()} when result: term()
  def bound({:snooze, _seconds} = snooze, %Oban.Job{} = job, opts) do
    if executions(job) >= Keyword.fetch!(opts, :max_snoozes),
      do: {:error, Keyword.fetch!(opts, :reason)},
      else: snooze
  end

  def bound(result, %Oban.Job{}, _opts), do: result

  defp jitter(0), do: 0
  defp jitter(max) when is_integer(max) and max > 0, do: :rand.uniform(max)
end
