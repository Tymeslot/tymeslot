defmodule Tymeslot.Meetings.AttendeeNotifications.DispatcherQueries do
  @moduledoc """
  Ecto queries over the `Oban.Job` rows of the worker
  `Tymeslot.Meetings.AttendeeNotifications.Dispatcher` schedules, which each
  function takes as `worker`, found by the `event_id` and `kind` in their args.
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

  defp event_jobs(worker, event_id, kind) when is_integer(event_id) and is_binary(kind) do
    event_id = Integer.to_string(event_id)

    Oban.Job
    |> where([j], j.worker == ^Worker.to_string(worker))
    |> where([j], fragment("?->>'event_id' = ?", j.args, ^event_id))
    |> where([j], fragment("?->>'kind' = ?", j.args, ^kind))
  end
end
