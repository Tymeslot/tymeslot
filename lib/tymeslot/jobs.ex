defmodule Tymeslot.Jobs do
  @moduledoc """
  Background-job context: the entry point for everything callers need to know
  about Oban's job table.

  Workers schedule their own jobs through `Oban` directly; what this context
  covers is the other direction, reading and repairing the queue. Maintenance
  workers ask it whether a run of their own is already pending, a domain asks
  it to retire the jobs a meeting, seat or user no longer needs, and the queue
  monitor asks it what has accumulated or got stuck.

  Callers outside `Tymeslot.Jobs` use this module rather than
  `Tymeslot.Jobs.ObanJobQueries`, which is the data-access layer behind it.
  """

  alias Tymeslot.Jobs.ObanJobQueries

  @doc """
  Returns the args currently stored on a job's row, or `nil` when no row exists.
  See `Tymeslot.Jobs.ObanJobQueries.get_current_args/1` for why a running worker
  rereads them.
  """
  defdelegate get_current_args(job), to: ObanJobQueries

  @doc """
  Counts `worker`'s jobs whose args contain `args`, inserted at or after
  `since`, with the oldest one's insertion time. See
  `Tymeslot.Jobs.ObanJobQueries.count_inserted_since/3`.
  """
  defdelegate count_inserted_since(worker, args, since), to: ObanJobQueries

  @doc """
  Whether a job of `worker` whose args contain `args` is waiting out an
  error's backoff. See `Tymeslot.Jobs.ObanJobQueries.backing_off?/2`.
  """
  defdelegate backing_off?(worker, args), to: ObanJobQueries

  @doc """
  Whether another of `worker`'s jobs whose args contain `args` started
  executing before `job` and is executing still. See
  `Tymeslot.Jobs.ObanJobQueries.earlier_job_executing?/3`.
  """
  defdelegate earlier_job_executing?(worker, args, job), to: ObanJobQueries

  @doc """
  Whether another of `worker`'s jobs whose args contain `args` was inserted
  before `job`, has run and waits to run again. See
  `Tymeslot.Jobs.ObanJobQueries.older_job_waiting?/3`.
  """
  defdelegate older_job_waiting?(worker, args, job), to: ObanJobQueries

  @doc """
  Whether `worker` has a job inserted after `job` whose args contain `args`,
  and that was not given up on. See `Tymeslot.Jobs.ObanJobQueries.newer_job?/3`.
  """
  defdelegate newer_job?(worker, args, job), to: ObanJobQueries

  @doc """
  User ids that already have a pending job for any of `actions` on `worker_module`.
  """
  defdelegate user_ids_with_pending_jobs_for_actions(worker_module, actions), to: ObanJobQueries

  @doc """
  Jobs still marked `executing` since before `threshold_datetime`.
  """
  defdelegate get_stuck_executing_jobs(threshold_datetime), to: ObanJobQueries

  @doc """
  The worker of each job in `ids` whose row still exists, as `%{id => worker}`.
  """
  defdelegate workers_by_id(ids), to: ObanJobQueries

  @doc """
  Moves a job that is still `executing` to `discarded`, recording
  `error_info` against it; `{:error, :no_longer_executing}` if it has since
  finished or moved on.
  """
  defdelegate update_job_to_discarded(job, error_info), to: ObanJobQueries

  @doc """
  Deletes every pending job a worker holds for one meeting, on any queue.
  """
  defdelegate delete_meeting_jobs(worker_module, meeting_id), to: ObanJobQueries

  @doc """
  Deletes a worker's waiting jobs whose args contain `args_match` and which
  were inserted before `inserted_before`, on any queue.
  """
  defdelegate delete_older_jobs(worker_module, args_match, inserted_before), to: ObanJobQueries

  @doc """
  Deletes every pending job a worker holds for one group-meeting seat, on any
  queue.
  """
  defdelegate delete_participant_jobs(worker_module, participant_id), to: ObanJobQueries

  @doc """
  Whether a job of `worker` for one meeting has not finished yet: it is queued,
  scheduled, running, waiting to retry or suspended. Lets a caller tell that a
  write the worker was queued to make has yet to land.
  """
  defdelegate pending_meeting_job?(worker, meeting_id), to: ObanJobQueries

  @doc """
  Whether a job of `worker` for one meeting is still pending, or completed at
  or after `since`. Lets a caller holding a copy of what the worker writes, read
  from `since` on, tell that the copy may predate the worker's latest write.
  """
  defdelegate meeting_job_since?(worker, meeting_id, since), to: ObanJobQueries

  @doc """
  Whether a job of `worker` whose args contain `args` is still pending, or
  completed at or after `since`. See `Tymeslot.Jobs.ObanJobQueries.job_since?/3`.
  """
  defdelegate job_since?(worker, args, since), to: ObanJobQueries

  @doc """
  Deletes every pending job naming the user id or one of the meeting ids. See
  `Tymeslot.Jobs.ObanJobQueries.delete_pending_account_jobs/2`.
  """
  defdelegate delete_pending_account_jobs(user_id, meeting_ids), to: ObanJobQueries

  @doc "Deletes a worker's pending jobs for one user id."
  defdelegate delete_user_jobs(worker_module, user_id), to: ObanJobQueries

  @doc "Deletes a worker's pending jobs for one connected Stripe account."
  defdelegate delete_connect_account_jobs(worker_module, stripe_account_id), to: ObanJobQueries

  @doc """
  Queues holding jobs older than `recent_cutoff`, with their depth.
  """
  defdelegate list_accumulated_jobs(recent_cutoff), to: ObanJobQueries

  @doc """
  Jobs sitting `available` past `cutoff_time` with nothing recent behind them.
  """
  defdelegate list_stuck_available_jobs(cutoff_time, recent_cutoff), to: ObanJobQueries

  @doc """
  Jobs sitting `retryable` past `cutoff_time` with nothing recent behind them.
  """
  defdelegate list_stuck_retryable_jobs(now, cutoff_time, recent_cutoff), to: ObanJobQueries
end
