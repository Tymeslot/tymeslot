defmodule Tymeslot.Jobs.ObanJobQueries do
  @moduledoc """
  Query interface for Oban job-related database operations.
  """
  import Ecto.Query, warn: false
  alias Oban.Job
  alias Oban.Worker
  alias Tymeslot.Repo

  # Every state a job has not finished in: Oban's own `:incomplete` group
  # (available, scheduled, executing, retryable, suspended), the one a worker
  # declaring `unique: [states: :incomplete]` is held to. Every "is one still
  # pending?" question here asks it of this list, so none can let a duplicate
  # through that a worker's uniqueness would refuse.
  @incomplete_states Enum.map(Job.unique_states(:incomplete), &Atom.to_string/1)

  # The incomplete states a job can be deleted from: not `executing`, whose
  # process is running and would carry on, and not `suspended`, which belongs
  # to whoever suspended it.
  @deletable_states ~w(available scheduled retryable)

  @doc """
  Counts the jobs in each of `states`, per queue, as a map keyed by
  `{queue, state}`. A queue and state with no jobs is absent from the map.
  """
  @spec count_by_queue_and_state([Job.unique_state()]) :: %{
          {String.t(), Job.unique_state()} => non_neg_integer()
        }
  def count_by_queue_and_state(states) when is_list(states) do
    state_names = Enum.map(states, &Atom.to_string/1)

    from(j in Job,
      where: j.state in ^state_names,
      group_by: [j.queue, j.state],
      select: {j.queue, j.state, count(j.id)}
    )
    |> Repo.all()
    |> Map.new(fn {queue, state, count} -> {{queue, String.to_existing_atom(state)}, count} end)
  end

  @doc """
  Returns the args currently stored on a job's row, or `nil` when no row exists.

  A worker whose uniqueness covers `:executing` with `replace: [:args]` can have
  its row's args rewritten by a conflicting insert while it runs; the running
  process only ever sees the args it started with. Rereading the row is how such
  a worker notices the replacement before it finishes.
  """
  @spec get_current_args(Job.t()) :: map() | nil
  def get_current_args(%Job{id: id}) when is_integer(id) do
    Repo.one(from(j in Job, where: j.id == ^id, select: j.args))
  end

  def get_current_args(%Job{}), do: nil

  @doc """
  Counts the jobs of `worker` whose args contain `args` (JSON containment,
  served by Oban's GIN index on `args`) inserted at or after `since`, in any
  state. Returns the count and the oldest such job's `inserted_at`, `nil`
  when there is none.
  """
  @spec count_inserted_since(module(), map(), DateTime.t()) ::
          {non_neg_integer(), DateTime.t() | nil}
  def count_inserted_since(worker, args, %DateTime{} = since) when is_map(args) do
    worker_name = normalize_worker_name(worker)

    Repo.one(
      from(j in Job,
        where: j.worker == ^worker_name,
        where: fragment("? @> ?", j.args, ^args),
        where: j.inserted_at >= ^since,
        select: {count(j.id), min(j.inserted_at)}
      )
    )
  end

  @doc """
  Whether a job of `worker` whose args contain `args` is waiting out an
  error: `retryable` after a failed attempt, or `scheduled` by a snooze (an
  open circuit breaker, a provider's rate limit), which Oban counts in the
  job's `meta` under `"snoozed"`.
  """
  @spec backing_off?(module(), map()) :: boolean()
  def backing_off?(worker, args) when is_map(args) do
    worker_name = normalize_worker_name(worker)

    Repo.exists?(
      from(j in Job,
        where: j.worker == ^worker_name,
        where: fragment("? @> ?", j.args, ^args),
        where:
          j.state == "retryable" or
            (j.state == "scheduled" and fragment("(?->>'snoozed') IS NOT NULL", j.meta))
      )
    )
  end

  @doc """
  Returns distinct `user_id` values from `args` for jobs of the given worker
  whose `args["action"]` is in `actions` and whose state is not yet terminal
  (`available`, `scheduled`, `executing`, `retryable`, or `suspended`).

  `suspended` jobs are included so this check agrees with the workers' Oban
  `unique: [states: ...]` guards — a suspended job is still pending and must
  not allow a duplicate to be enqueued.

  Useful for workers that must avoid enqueueing additional actions for a user
  while any related action is still pending.
  """
  @spec user_ids_with_pending_jobs_for_actions(module() | String.t(), [String.t()]) :: [
          integer()
        ]
  def user_ids_with_pending_jobs_for_actions(worker, actions) do
    worker_name = normalize_worker_name(worker)

    Repo.all(
      from(j in Job,
        where: j.worker == ^worker_name,
        where: j.state in ^@incomplete_states,
        where: fragment("?->>'action' = ANY(?)", j.args, ^actions),
        distinct: true,
        select: fragment("(?->>'user_id')::bigint", j.args)
      )
    )
  end

  @doc """
  Gets all stuck executing jobs older than the given threshold.
  """
  @spec get_stuck_executing_jobs(DateTime.t()) :: [Job.t()]
  def get_stuck_executing_jobs(threshold_datetime) do
    query =
      from(j in Job,
        where: j.state == "executing",
        where: j.attempted_at < ^threshold_datetime,
        select: j
      )

    Repo.all(query)
  end

  @doc """
  Returns the worker of each job in `ids` whose row still exists, as a map of
  job id to worker name. Ids without a row are left out.
  """
  @spec workers_by_id([integer()]) :: %{integer() => String.t()}
  def workers_by_id([]), do: %{}

  def workers_by_id(ids) when is_list(ids) do
    from(j in Job, where: j.id in ^ids, select: {j.id, j.worker})
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Moves a job that is still `executing` to `discarded`, appending
  `error_info` to its errors.

  Guarded on the row's state rather than on the struct the caller read: a job
  that completed, or was retried, between that read and this write is left
  as it is and reported `{:error, :no_longer_executing}`.
  """
  @spec update_job_to_discarded(Job.t(), map()) ::
          {:ok, :discarded} | {:error, :no_longer_executing}
  def update_job_to_discarded(%Job{id: id}, error_info) do
    {count, _rows} =
      Repo.update_all(
        from(j in Job,
          where: j.id == ^id and j.state == "executing",
          update: [
            set: [
              state: "discarded",
              discarded_at: ^DateTime.utc_now(),
              errors: fragment("array_append(?, ?)", j.errors, type(^error_info, :map))
            ]
          ]
        ),
        []
      )

    if count == 1, do: {:ok, :discarded}, else: {:error, :no_longer_executing}
  end

  @doc """
  The args of every incomplete job of `worker` (Oban's `:incomplete` group:
  waiting, scheduled, retrying, executing and suspended).
  """
  @spec incomplete_job_args(module() | String.t()) :: [map()]
  def incomplete_job_args(worker) do
    worker_name = normalize_worker_name(worker)
    states = Enum.map(Job.unique_states(:incomplete), &Atom.to_string/1)

    Repo.all(
      from(j in Job, where: j.worker == ^worker_name and j.state in ^states, select: j.args)
    )
  end

  @doc """
  Narrows `query` to the rows of the binding named `binding` (an `id` column)
  that have no incomplete job of `worker` whose `args["user_id"]` is that id.

  "Incomplete" is Oban's own group (`Oban.Job.unique_states(:incomplete)`:
  waiting, scheduled, retrying, executing and suspended), the one a worker
  declaring `unique: [states: :incomplete]` is held to. A suspended job is
  counted because such a worker would reject a new insert while it exists, so
  a sweep that treated it as absent would try again on every run.
  """
  @spec without_incomplete_user_job(Ecto.Queryable.t(), module(), atom()) :: Ecto.Query.t()
  def without_incomplete_user_job(query, worker, binding) when is_atom(binding) do
    worker_name = normalize_worker_name(worker)

    where(
      query,
      [],
      not exists(
        from(j in Job,
          where: j.worker == ^worker_name,
          where: j.state in ^@incomplete_states,
          where: fragment("?->>'user_id' = ?::text", j.args, parent_as(^binding).id)
        )
      )
    )
  end

  @doc """
  Deletes every pending job a worker holds for one meeting, on any queue.
  """
  @spec delete_meeting_jobs(module(), term()) :: {non_neg_integer(), nil}
  def delete_meeting_jobs(worker_module, meeting_id) do
    args_match = %{"meeting_id" => meeting_id}
    delete_pending_jobs(worker_module, args_match)
  end

  @doc """
  Deletes the jobs of `worker_module` whose args contain `args_match`, that
  are waiting to run and were inserted before `inserted_before`, on any queue.
  """
  @spec delete_older_jobs(module(), map(), DateTime.t()) :: {non_neg_integer(), nil}
  def delete_older_jobs(worker_module, args_match, %DateTime{} = inserted_before) do
    worker_module
    |> pending_jobs_query(args_match)
    |> where([j], j.inserted_at < ^inserted_before)
    |> Repo.delete_all()
  end

  @doc """
  Deletes every pending job `worker_module` holds for one group-meeting seat,
  by its `"participant_id"` argument.
  """
  @spec delete_participant_jobs(module(), term()) :: {non_neg_integer(), nil}
  def delete_participant_jobs(worker_module, participant_id),
    do: delete_pending_jobs(worker_module, %{"participant_id" => participant_id})

  @doc """
  Deletes every job still waiting to run whose args name `user_id` or one of
  `meeting_ids`, on any queue and for any worker. Run once an account has
  been deleted: nothing queued for it may run later, and no reminder may keep
  a guest's address in its args.

  A job already `executing` is left alone; it finds its rows gone and ends.
  """
  @spec delete_pending_account_jobs(integer(), [term()]) :: {non_neg_integer(), nil}
  def delete_pending_account_jobs(user_id, meeting_ids)
      when is_integer(user_id) and is_list(meeting_ids) do
    user_id = Integer.to_string(user_id)
    meeting_ids = Enum.map(meeting_ids, &to_string/1)

    Job
    |> where([j], j.state in @deletable_states)
    |> where(
      [j],
      fragment("?->>'user_id' = ?", j.args, ^user_id) or
        fragment("?->>'meeting_id' = ANY(?)", j.args, ^meeting_ids)
    )
    |> Repo.delete_all()
  end

  @doc "Deletes `worker_module`'s pending jobs whose args carry `user_id`."
  @spec delete_user_jobs(module(), integer()) :: {non_neg_integer(), nil}
  def delete_user_jobs(worker_module, user_id) when is_integer(user_id),
    do: delete_pending_jobs(worker_module, %{"user_id" => user_id})

  @doc "Deletes `worker_module`'s pending jobs whose args carry `stripe_account_id`."
  @spec delete_connect_account_jobs(module(), String.t()) :: {non_neg_integer(), nil}
  def delete_connect_account_jobs(worker_module, stripe_account_id)
      when is_binary(stripe_account_id),
      do: delete_pending_jobs(worker_module, %{"stripe_account_id" => stripe_account_id})

  defp delete_pending_jobs(worker_module, args_match) do
    worker_module
    |> pending_jobs_query(args_match)
    |> Repo.delete_all()
  end

  @doc """
  The jobs of `worker_module`, on any queue, that are still waiting to run
  and can be deleted (`available`, `scheduled` or `retryable`) and whose args
  contain `args_match`.
  """
  @spec pending_jobs_query(module(), map()) :: Ecto.Query.t()
  def pending_jobs_query(worker_module, args_match) do
    worker_name = normalize_worker_name(worker_module)

    Job
    |> where([j], j.worker == ^worker_name)
    |> where([j], j.state in @deletable_states)
    |> where([j], fragment("? @> ?::jsonb", j.args, type(^args_match, :map)))
  end

  # The queue health queries below age a job by `scheduled_at`, when it was last
  # due, never by `inserted_at`. Oban makes a due job `available` without
  # touching either, so a reminder enqueued a month ahead has an old
  # `inserted_at` the moment it falls due on time.

  @doc """
  Counts the available jobs of each queue that fell due after `recent_cutoff`.
  Returns a list of `{queue_name, count}` tuples.
  """
  @spec list_accumulated_jobs(DateTime.t()) :: [{String.t(), non_neg_integer()}]
  def list_accumulated_jobs(recent_cutoff) do
    Repo.all(
      from(j in Job,
        where: j.state == "available",
        where: j.scheduled_at > ^recent_cutoff,
        group_by: j.queue,
        select: {j.queue, count(j.id)}
      )
    )
  end

  @doc """
  Counts the available jobs of each queue that fell due before `cutoff_time`,
  leaving out those due before `recent_cutoff`.
  Returns a list of `{queue_name, count}` tuples.
  """
  @spec list_stuck_available_jobs(DateTime.t(), DateTime.t()) ::
          [{String.t(), non_neg_integer()}]
  def list_stuck_available_jobs(cutoff_time, recent_cutoff) do
    Repo.all(
      from(j in Job,
        where: j.state == "available",
        where: j.scheduled_at < ^cutoff_time,
        where: j.scheduled_at > ^recent_cutoff,
        group_by: j.queue,
        select: {j.queue, count(j.id)}
      )
    )
  end

  @doc """
  Lists queues with retryable jobs past their scheduled retry time.
  Returns a list of `{queue_name, count}` tuples.
  """
  @spec list_stuck_retryable_jobs(DateTime.t(), DateTime.t(), DateTime.t()) ::
          [{String.t(), non_neg_integer()}]
  def list_stuck_retryable_jobs(now, cutoff_time, recent_cutoff) do
    Repo.all(
      from(j in Job,
        where: j.state == "retryable",
        where: j.scheduled_at < ^now,
        where: j.scheduled_at < ^cutoff_time,
        where: j.scheduled_at > ^recent_cutoff,
        group_by: j.queue,
        select: {j.queue, count(j.id)}
      )
    )
  end

  @doc """
  Whether another job of `worker` whose args contain `args` (`@>`) started
  executing before `job` did and is executing still.

  "Before" is the order the jobs were fetched in, `attempted_at` with the id as
  a tie-break, not the order they were enqueued in. Enqueue order is not start
  order: priorities differ by action, a retry runs again under its old id, and
  a job snoozed behind a third one can wake after a newer job has begun. The
  order is strict, so of any two executing jobs exactly one sees the other,
  and the queue cannot wedge with both sides waiting.

  Oban's `unique` cannot express this: it decides whether a job is inserted at
  all, whereas this is about when an inserted job may run.
  """
  @spec earlier_job_executing?(module() | String.t(), map(), Job.t()) :: boolean()
  def earlier_job_executing?(worker, args, %Job{id: id, attempted_at: %DateTime{} = started})
      when is_map(args) and is_integer(id) do
    worker_name = normalize_worker_name(worker)

    Repo.exists?(
      from(j in Job,
        where: j.id != ^id,
        where: j.state == "executing",
        where: j.worker == ^worker_name,
        where: fragment("? @> ?", j.args, ^args),
        where: j.attempted_at < ^started or (j.attempted_at == ^started and j.id < ^id)
      )
    )
  end

  @doc """
  Whether another job of `worker` whose args contain `args` (`@>`) was inserted
  before `job`, has run without finishing and waits to run again. A job that was
  never stored has none.
  """
  @spec older_job_waiting?(module(), map(), Job.t()) :: boolean()
  def older_job_waiting?(worker, args, %Job{id: id}) when is_map(args) and is_integer(id) do
    worker
    |> pending_jobs_query(args)
    |> where([j], j.id < ^id and not is_nil(j.attempted_at))
    |> Repo.exists?()
  end

  def older_job_waiting?(_worker, args, %Job{id: nil}) when is_map(args), do: false

  @doc """
  Whether `worker` has a job inserted after `job` whose args contain `args`
  (`@>`), in any state but given up on: one that has done, is doing or will do
  the same work from a later reading. A job that was never stored has none.
  """
  @spec newer_job?(module() | String.t(), map(), Job.t()) :: boolean()
  def newer_job?(worker, args, %Job{id: id}) when is_map(args) and is_integer(id) do
    worker_name = normalize_worker_name(worker)

    Repo.exists?(
      from(j in Job,
        where: j.id > ^id,
        where: j.worker == ^worker_name,
        where: j.state not in ["cancelled", "discarded"],
        where: fragment("? @> ?", j.args, ^args)
      )
    )
  end

  def newer_job?(_worker, args, %Job{id: nil}) when is_map(args), do: false

  @doc """
  Whether a job of `worker` for `meeting_id` has not finished yet, that is, is
  `available`, `scheduled`, `executing`, `retryable` or `suspended`.

  Callers use it to tell that a write the worker was queued to make is still to
  come (or in flight), so what that write will change must not be second-guessed
  meanwhile.
  """
  @spec pending_meeting_job?(module() | String.t(), term()) :: boolean()
  def pending_meeting_job?(worker, meeting_id) do
    worker_name = normalize_worker_name(worker)

    Repo.exists?(
      from(j in Job,
        where: j.worker == ^worker_name,
        where: j.state in ^@incomplete_states,
        where: fragment("?->>'meeting_id' = ?", j.args, ^to_string(meeting_id))
      )
    )
  end

  @doc """
  Whether a job of `worker` for `meeting_id` is still pending (as
  `pending_meeting_job?/2` asks) or completed at or after `since`.

  A caller holding a copy of something the worker writes, read from the outside
  world starting at `since`, uses it to tell whether that copy may predate the
  worker's latest write: a job that completed while the copy was being read can
  have landed after the part that matters was read. Discarded and cancelled
  jobs wrote nothing, so they never count.
  """
  @spec meeting_job_since?(module() | String.t(), term(), DateTime.t()) :: boolean()
  def meeting_job_since?(worker, meeting_id, %DateTime{} = since) do
    worker_name = normalize_worker_name(worker)

    Repo.exists?(
      from(j in Job,
        where: j.worker == ^worker_name,
        where: fragment("?->>'meeting_id' = ?", j.args, ^to_string(meeting_id)),
        where:
          j.state in ^@incomplete_states or
            (j.state == "completed" and j.completed_at >= ^since)
      )
    )
  end

  @doc """
  Whether a job of `worker` whose args contain `args` is still pending,
  however long ago it was inserted, or completed at or after `since`. A
  worker's own `unique` period cannot ask this: it measures every state from
  one timestamp, and a job kept waiting by snoozes outlives the period.
  """
  @spec job_since?(module(), map(), DateTime.t()) :: boolean()
  def job_since?(worker, args, %DateTime{} = since) when is_map(args) do
    worker_name = normalize_worker_name(worker)

    Repo.exists?(
      from(j in Job,
        where: j.worker == ^worker_name,
        where: fragment("? @> ?", j.args, ^args),
        where:
          j.state in ^@incomplete_states or
            (j.state == "completed" and j.completed_at >= ^since)
      )
    )
  end

  # Oban stores worker names without the "Elixir." prefix; `Worker.to_string/1`
  # normalises a module into that form so a match against `j.worker` can't
  # silently miss every job. Callers that already hold the stored name (e.g. a
  # worker's own `to_string(__MODULE__)`-shaped literal) pass it straight through.
  defp normalize_worker_name(worker) when is_atom(worker), do: Worker.to_string(worker)
  defp normalize_worker_name(worker) when is_binary(worker), do: worker
end
