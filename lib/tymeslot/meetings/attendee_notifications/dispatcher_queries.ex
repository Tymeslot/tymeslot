defmodule Tymeslot.Meetings.AttendeeNotifications.DispatcherQueries do
  @moduledoc """
  Ecto queries over the `Oban.Job` rows of the worker
  `Tymeslot.Meetings.AttendeeNotifications.Dispatcher` schedules, which each
  function takes as `worker`, found by the `event_id` and `kind` in their args,
  or by the event's integration and uid (`take_membership/3`).
  """

  import Ecto.Query, warn: false

  alias Oban.Worker
  alias Tymeslot.Repo

  @active_states ~w(available scheduled)

  @doc """
  Deletes any scheduled/available `worker` jobs for the given `event_id` +
  `kind`. Returns the number of deleted rows.
  """
  @spec delete_pending(module(), integer, binary) :: non_neg_integer
  def delete_pending(worker, event_id, kind) do
    {count, _rows} =
      worker
      |> event_jobs(event_id, kind)
      |> where([j], j.state in ^@active_states)
      |> Repo.delete_all()

    count
  end

  @doc """
  Marks any scheduled/available `worker` jobs for the given `event_id` +
  `kind` as having run now, so that `sent_for?/4` finds what they were for
  sent. Returns the number of jobs marked.
  """
  @spec complete_pending(module(), integer, binary) :: non_neg_integer
  def complete_pending(worker, event_id, kind) do
    now = DateTime.utc_now()

    {count, _rows} =
      worker
      |> event_jobs(event_id, kind)
      |> where([j], j.state in ^@active_states)
      |> Repo.update_all(set: [state: "completed", attempted_at: now, completed_at: now])

    count
  end

  @doc """
  When the earliest scheduled/available `worker` job for the given `event_id`
  + `kind` is due, or nil when none is waiting.
  """
  @spec pending_due_at(module(), integer, binary) :: DateTime.t() | nil
  def pending_due_at(worker, event_id, kind) do
    worker
    |> event_jobs(event_id, kind)
    |> where([j], j.state in ^@active_states)
    |> select([j], min(j.scheduled_at))
    |> Repo.one()
  end

  @doc """
  Returns true if a `worker` job for the given `event_id` + `kind`, scheduled
  for `due_at` or later, has started sending (it is running, has run or is
  retrying).
  """
  @spec sent_for?(module(), integer, binary, DateTime.t()) :: boolean
  def sent_for?(worker, event_id, kind, %DateTime{} = due_at) do
    worker
    |> event_jobs(event_id, kind)
    |> where([j], j.state in ~w(executing completed retryable))
    |> where([j], j.scheduled_at >= ^due_at)
    |> Repo.exists?()
  end

  @doc """
  Returns true if a scheduled/available `worker` job exists for the given
  `event_id` + `kind`.
  """
  @spec pending?(module(), integer, binary) :: boolean
  def pending?(worker, event_id, kind) do
    worker
    |> event_jobs(event_id, kind)
    |> where([j], j.state in ^@active_states)
    |> Repo.exists?()
  end

  @doc """
  Those of `event_ids` with a scheduled/available `worker` job for `kind`.
  """
  @spec pending_event_ids(module(), [integer], binary) :: [integer]
  def pending_event_ids(worker, event_ids, kind) do
    ids = Enum.map(event_ids, &Integer.to_string/1)

    Oban.Job
    |> where([j], j.worker == ^Worker.to_string(worker))
    |> where([j], j.state in ^@active_states)
    |> where([j], fragment("?->>'event_id' = ANY(?)", j.args, ^ids))
    |> where([j], fragment("?->>'kind' = ?", j.args, ^kind))
    |> select([j], fragment("(?->>'event_id')::bigint", j.args))
    |> Repo.all()
  end

  @doc """
  Deletes the `worker` job waiting to tell of a change of who attends the
  event `uid` of the integration, and answers its args, nil when none waits.
  One already running is left to finish.
  """
  @spec take_membership(module(), integer(), String.t()) :: map() | nil
  def take_membership(worker, integration_id, uid) do
    integration_id = Integer.to_string(integration_id)

    {_count, args} =
      Oban.Job
      |> where([j], j.worker == ^Worker.to_string(worker))
      |> where([j], j.state in ~w(available scheduled retryable))
      |> where([j], fragment("?->>'calendar_integration_id' = ?", j.args, ^integration_id))
      |> where([j], fragment("?->>'uid' = ?", j.args, ^uid))
      |> select([j], j.args)
      |> Repo.delete_all()

    List.first(args)
  end

  defp event_jobs(worker, event_id, kind) when is_integer(event_id) and is_binary(kind) do
    event_id = Integer.to_string(event_id)

    Oban.Job
    |> where([j], j.worker == ^Worker.to_string(worker))
    |> where([j], fragment("?->>'event_id' = ?", j.args, ^event_id))
    |> where([j], fragment("?->>'kind' = ?", j.args, ^kind))
  end
end
