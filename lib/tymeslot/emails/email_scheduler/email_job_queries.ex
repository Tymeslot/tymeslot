defmodule Tymeslot.Emails.EmailScheduler.EmailJobQueries do
  @moduledoc """
  Queries over the email jobs `Tymeslot.Workers.EmailWorker` holds on the
  `emails` queue, found by the action and the meeting or poll in their args.

  Action names are stored in job args, so the strings matched here are the
  ones jobs already in the queue carry and cannot be renamed.
  """
  import Ecto.Query, warn: false
  alias Oban.Job
  alias Oban.Worker
  alias Tymeslot.Jobs.ObanJobQueries
  alias Tymeslot.Repo
  alias Tymeslot.Workers.EmailWorker

  @queue "emails"

  # Every state a job has not finished in; see `Tymeslot.Jobs.ObanJobQueries`.
  @incomplete_states Enum.map(Job.unique_states(:incomplete), &Atom.to_string/1)

  @doc "Deletes any pending email job for one meeting and one action."
  @spec delete_jobs_by_action(String.t(), term()) :: {non_neg_integer(), nil}
  def delete_jobs_by_action(action, meeting_id),
    do: delete_pending(%{"action" => action, "meeting_id" => meeting_id})

  @doc """
  Deletes the pending email jobs for the action and meeting `args` names
  whose args are anything but `args` exactly: the jobs a job with `args`
  replaces. One with the same args is kept, for the caller's uniqueness to
  settle.
  """
  @spec delete_superseded_jobs(%{String.t() => term()}) :: {non_neg_integer(), nil}
  def delete_superseded_jobs(%{"action" => action, "meeting_id" => meeting_id} = args) do
    %{"action" => action, "meeting_id" => meeting_id}
    |> pending_query()
    |> where([j], fragment("? <> ?::jsonb", j.args, type(^args, :map)))
    |> Repo.delete_all()
  end

  @doc "Makes the email jobs scheduled for later, for one meeting and one action, due now."
  @spec run_now(String.t(), term()) :: {non_neg_integer(), nil}
  def run_now(action, meeting_id) do
    %{"action" => action, "meeting_id" => meeting_id}
    |> pending_query()
    |> where([j], j.state == "scheduled")
    |> Repo.update_all(set: [state: "available", scheduled_at: DateTime.utc_now()])
  end

  @doc """
  Whether an email job whose args contain `args_match` was queued between
  `since` and `until`, and not dropped or given up on since.
  """
  @spec queued_between?(map(), DateTime.t(), DateTime.t()) :: boolean()
  def queued_between?(args_match, %DateTime{} = since, %DateTime{} = until) do
    Job
    |> where([j], j.worker == ^worker_name())
    |> where([j], j.queue == @queue and j.state not in ["cancelled", "discarded"])
    |> where([j], fragment("? @> ?::jsonb", j.args, type(^args_match, :map)))
    |> where([j], j.inserted_at >= ^since and j.inserted_at <= ^until)
    |> Repo.exists?()
  end

  @doc "Deletes a meeting's pending reminder email jobs."
  @spec delete_reminder_jobs(term()) :: {non_neg_integer(), nil}
  def delete_reminder_jobs(meeting_id),
    do: delete_pending(%{"action" => "send_reminder_emails", "meeting_id" => meeting_id})

  @doc """
  Returns `{meeting_id, reminder_value, reminder_unit}` for every reminder
  email job still to run for one of `meeting_ids`, in one query however many
  meetings are asked about.

  "Still to run" is every non-terminal state, `executing` and `suspended`
  included: such a job has not finished, so its reminder is still coming.
  """
  @spec pending_reminder_jobs([term()]) :: [{term(), term(), term()}]
  def pending_reminder_jobs([]), do: []

  def pending_reminder_jobs(meeting_ids) when is_list(meeting_ids) do
    meeting_ids = Enum.map(meeting_ids, &to_string/1)

    Repo.all(
      from(j in Job,
        where: j.worker == ^worker_name(),
        where: j.queue == @queue,
        where: j.state in ^@incomplete_states,
        where: fragment("?->>'action' = 'send_reminder_emails'", j.args),
        where: fragment("?->>'meeting_id' = ANY(?)", j.args, ^meeting_ids),
        select: {
          fragment("?->'meeting_id'", j.args),
          fragment("?->'reminder_value'", j.args),
          fragment("?->'reminder_unit'", j.args)
        }
      )
    )
  end

  @doc """
  Deletes a poll's pending email jobs (deadline reminders and host nudges)
  whose args also contain `args_match`; with none, every one of them.
  """
  @spec delete_poll_jobs(term(), map()) :: {non_neg_integer(), nil}
  def delete_poll_jobs(poll_id, args_match \\ %{}),
    do: delete_pending(Map.put(args_match, "poll_id", poll_id))

  @doc """
  Deletes a poll's deadline reminders scheduled by v1.30.0 and earlier, which
  carry no `deadline_at`, while they are still waiting for their time. Their
  uniqueness ignores the deadline, so a reminder scheduled now for the same
  time would not be recognised as theirs and both would go out.

  Only `scheduled` jobs, the ones still in the future: one already due or
  retrying has no replacement to defer to, since a reminder whose time has
  passed is not scheduled again.
  """
  @spec delete_legacy_poll_reminders(term()) :: {non_neg_integer(), nil}
  def delete_legacy_poll_reminders(poll_id) do
    args_match = %{"action" => "send_poll_deadline_reminders", "poll_id" => poll_id}

    Job
    |> where([j], j.worker == ^worker_name())
    |> where([j], j.queue == @queue and j.state == "scheduled")
    |> where([j], fragment("? @> ?::jsonb", j.args, type(^args_match, :map)))
    |> where([j], not fragment("jsonb_exists(?, 'deadline_at')", j.args))
    |> Repo.delete_all()
  end

  defp delete_pending(args_match), do: args_match |> pending_query() |> Repo.delete_all()

  defp pending_query(args_match) do
    EmailWorker
    |> ObanJobQueries.pending_jobs_query(args_match)
    |> where([j], j.queue == @queue)
  end

  defp worker_name, do: Worker.to_string(EmailWorker)
end
