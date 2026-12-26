defmodule Tymeslot.Infrastructure.ErrorTracking.ObanOutcomes do
  @moduledoc """
  Records the Oban jobs that end without running to completion and without
  raising, which ErrorTracker's own Oban integration never sees, and the jobs
  that fail, in that integration's place (see *Failed jobs* below).

  That integration listens to `[:oban, :job, :exception]` only: a job that
  raises, returns `{:error, reason}` or times out, including the final
  attempt that Oban then discards. Three other ways a job can end leave no
  trace there:

    * The worker returns `{:discard, reason}` or `{:cancel, reason}`. Oban
      reports that as `[:oban, :job, :stop]` with state `:discard` or
      `:cancelled`. This module records it through
      `Tymeslot.Infrastructure.ErrorTracking.report_error/3`, as a
      `Tymeslot.Infrastructure.ErrorTracking.JobDiscardedError`, unless the
      worker declares the outcome expected (below). Oban reports a job
      outcome as either `:stop` or `:exception`, never both, so no job
      outcome is recorded twice.
    * `Oban.Lifeline` discards an `executing` job that has used up its
      attempts, reported as `[:oban, :plugin, :stop]` with the jobs in
      `discarded_jobs`, as maps that do not name their worker. It is looked
      up with the function given to `attach/1`.
    * `Tymeslot.Workers.ObanMaintenanceWorker` moves a stuck job straight to
      `discarded`, which emits no telemetry at all; it calls
      `report_force_discarded/2` itself.

  The last two raise one `:oban_jobs_force_discarded` admin alert per sweep
  rather than an error each: no code failed, so there is no call site to
  group by, and the operator needs the count per worker and queue.

  ## Expected outcomes

  Most discards are a worker recognising that its work no longer applies (the
  meeting was deleted, the integration disconnected) or that only the user
  can fix it (credentials to reconnect, a webhook endpoint refusing
  deliveries). A worker says so by implementing
  `Tymeslot.Infrastructure.ExpectedJobOutcome`, next to the code that
  returns the reason. The job's worker is resolved from its name without
  creating atoms; when it does not export `expected_outcome?/1`, or the
  callback raises or returns anything but `true`, the outcome is recorded.

  One reason is expected of every worker, `:oauth_client_rejected`: a
  provider refuses this deployment's own OAuth app, which fails every job
  that calls it, and was reported as one error where it was met
  (`Tymeslot.Infrastructure.BreakerOutcome.client_rejected?/1`).

  ## Grouping

  ErrorTracker groups occurrences by exception kind and source frame, and a
  discard has no stacktrace. The recorded frame is therefore synthetic: the
  worker's `perform/1`, with the outcome and the reason's leading text as its
  file and line 0. So each worker and reason is one error, while the detail
  after a reason's first `": "` (an HTTP status line, a provider message)
  stays in the message and does not split it.

  ## Failed jobs

  A job that raises, returns `{:error, reason}`, times out or is killed is
  reported as `[:oban, :job, :exception]`. ErrorTracker's integration records
  it with the `job.*` context its `:start` handler put in the job's process.
  A timeout or a crash of a linked process is reported from a fresh task
  under Oban's foreman instead, which has no such context: the occurrence
  would carry no job id, and an alert about a failing admin alert email
  could not be recognised as one. `report_exception/1` therefore builds the
  `job.*` context from the job itself and passes it with the report.
  `Tymeslot.Infrastructure.ErrorTracking.SafeIntegrations` calls it in place
  of the integration's own handler.

  ErrorTracker gives an `{:error, reason}` returned by a worker a synthetic
  frame, the worker's `perform/1`, so every returned error of one worker is
  one error, retryable or not. An alert is raised for a new error or a
  regression only, so once a worker has failed an attempt, a later job of it
  that fails for good would raise nothing. A job's last failed attempt (state
  `:discard`) is therefore recorded here instead, as a `JobDiscardedError`
  with the outcome `:exhausted`, grouped, filtered through the worker's
  expected outcomes and masked exactly as a discard is. It is recorded once:
  not also as the failure itself. Its stacktrace is the synthetic frame,
  followed by the stacktrace of an exception the worker raised, so the
  error's source is the worker and the raise site is still stored.
  `Tymeslot.Infrastructure.ErrorTracking.Alerter` raises nothing for an
  attempt that can still be retried, so a job alerts when it is given up on,
  and a failure a retry recovers from alerts not at all.

  An attempt that can still be retried and returned `{:error, reason}` is
  not recorded at all when its worker declares the reason an expected wait
  (`expected_retry?/1` of `Tymeslot.Infrastructure.ExpectedJobOutcome`): the
  job is waiting for something outside it, not failing. Its last attempt is
  judged by `expected_outcome?/1`, as any other.

  Telemetry detaches a handler that raises, so `handle_event/4` never raises:
  a failure is logged, naming only its module, and dropped.
  """

  alias Oban.Worker
  alias Tymeslot.Infrastructure.AdminAlerts
  alias Tymeslot.Infrastructure.BreakerOutcome
  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.Infrastructure.ErrorTracking.HandledError
  alias Tymeslot.Infrastructure.ErrorTracking.JobDiscardedError
  alias Tymeslot.Infrastructure.ErrorTracking.ReasonScrubber
  alias Tymeslot.Infrastructure.Logging.LogFormat

  require Logger

  @handler_id "tymeslot-error-tracking-oban-outcomes"

  @events [
    [:oban, :job, :stop],
    [:oban, :plugin, :stop]
  ]

  @max_label_length 80
  @unknown_worker "unknown worker"

  @max_listed_job_ids 20

  @typedoc "Answers the worker of each job id whose row still exists."
  @type worker_lookup :: ([integer()] -> %{integer() => String.t()})

  @doc """
  Attaches the telemetry handler, which names the workers of the jobs
  `Oban.Lifeline` discards through `workers_by_id`. Idempotent, so safe to
  call on application restart inside the same BEAM.
  """
  @spec attach(worker_lookup()) :: :ok | {:error, :already_exists}
  def attach(workers_by_id) when is_function(workers_by_id, 1) do
    detach()

    :telemetry.attach_many(@handler_id, @events, &__MODULE__.handle_event/4, %{
      workers_by_id: workers_by_id
    })
  end

  @doc "Detaches the telemetry handler, if attached."
  @spec detach() :: :ok
  def detach do
    _detached = :telemetry.detach(@handler_id)
    :ok
  end

  @doc """
  Records the job failure reported by an `[:oban, :job, :exception]` event,
  with the job's context taken from `metadata.job` rather than from the
  reporting process. An attempt that can be retried is recorded as
  ErrorTracker's Oban integration records it, unless its worker declares the
  reason it returned an expected wait; the last attempt as the job being
  given up on (see *Failed jobs*). Raises when a retryable attempt's
  report fails; the caller guards against that.
  """
  @spec report_exception(map()) :: :ok
  def report_exception(%{job: %Oban.Job{} = job, state: :discard} = metadata) do
    reason = exhausted_reason(metadata)

    if not expected?(job.worker, reason),
      do: record(job, :exhausted, reason, Map.get(metadata, :stacktrace))

    :ok
  end

  def report_exception(%{job: %Oban.Job{} = job, reason: reason} = metadata) do
    if expected_retry?(job.worker, Map.get(metadata, :result)),
      do: :ok,
      else: report_failure(job, reason, metadata)
  end

  defp report_failure(job, reason, metadata) do
    state = Map.get(metadata, :state, :failure)
    exception = if is_exception(reason), do: reason, else: {Map.get(metadata, :kind), reason}

    _occurrence =
      ErrorTracker.report(
        exception,
        failure_stacktrace(job.worker, Map.get(metadata, :stacktrace)),
        Map.put(job_context(job), :state, state)
      )

    :ok
  end

  # What the worker failed with: the reason it returned, or what it raised,
  # threw or exited with.
  defp exhausted_reason(%{result: {:error, reason}}), do: reason
  defp exhausted_reason(%{reason: reason}), do: reason

  # ErrorTracker's integration uses the same synthetic frame, so an error
  # returned from a worker keeps the fingerprint it had before.
  defp failure_stacktrace(worker, [_frame | _more] = stacktrace) when is_binary(worker),
    do: stacktrace

  defp failure_stacktrace(worker, _none), do: [{worker_module(worker), :perform, 2, []}]

  # The keys ErrorTracker's Oban integration sets when the job starts, plus
  # the attempt limit `Tymeslot.Infrastructure.ObanLogger` adds.
  defp job_context(%Oban.Job{} = job) do
    %{
      "job.args" => job.args,
      "job.attempt" => job.attempt,
      "job.id" => job.id,
      "job.max_attempts" => job.max_attempts,
      "job.priority" => job.priority,
      "job.queue" => job.queue,
      "job.worker" => job.worker
    }
  end

  @doc false
  @spec handle_event([atom()], map(), map(), term()) :: :ok
  def handle_event(
        [:oban, :job, :stop],
        _measurements,
        %{state: state, job: %Oban.Job{worker: worker} = job, result: result},
        _config
      )
      when state in [:discard, :cancelled] do
    outcome = if state == :discard, do: :discard, else: :cancel
    reason = result_reason(result)

    if not expected?(worker, reason), do: record(job, outcome, reason, [])

    :ok
  rescue
    exception -> log_failure(inspect(exception.__struct__))
  catch
    kind, _reason -> log_failure(inspect(kind))
  end

  def handle_event(
        [:oban, :plugin, :stop],
        _measurements,
        %{plugin: Oban.Lifeline, discarded_jobs: [_job | _more] = jobs},
        %{workers_by_id: workers_by_id}
      ) do
    jobs |> with_workers(workers_by_id) |> report_force_discarded(Oban.Lifeline)
  rescue
    exception -> log_failure(inspect(exception.__struct__))
  catch
    kind, _reason -> log_failure(inspect(kind))
  end

  def handle_event(_event, _measurements, _metadata, _config), do: :ok

  @doc """
  Raises one `:oban_jobs_force_discarded` alert for `jobs`, discarded by
  `discarded_by` without their worker returning: the count, the jobs per
  worker and queue, and the first job ids. Does nothing for an empty list.

  Each job needs `:id` and `:queue`; one without a `:worker` is counted as an
  unknown worker in its queue.
  """
  @spec report_force_discarded([map()], module()) :: :ok
  def report_force_discarded([], _discarded_by), do: :ok

  def report_force_discarded(jobs, discarded_by) when is_list(jobs) do
    _result =
      AdminAlerts.report(:oban_jobs_force_discarded,
        summary: "Jobs discarded without running to completion",
        context: %{
          count: length(jobs),
          discarded_by: inspect(discarded_by),
          jobs: per_worker_and_queue(jobs),
          job_ids: job_ids(jobs)
        }
      )

    :ok
  end

  defp per_worker_and_queue(jobs) do
    jobs
    |> Enum.frequencies_by(&{Map.get(&1, :worker, @unknown_worker), &1.queue})
    |> Enum.sort()
    |> Enum.map_join("; ", fn {{worker, queue}, count} -> "#{worker} (#{queue}): #{count}" end)
  end

  # `Oban.Lifeline` reports plain maps of `:id`, `:queue` and `:state`. A job
  # whose row is gone by now stays without a worker.
  defp with_workers(jobs, workers_by_id) do
    workers = lookup_workers(workers_by_id, Enum.map(jobs, & &1.id))

    Enum.map(jobs, fn job ->
      case Map.fetch(workers, job.id) do
        {:ok, worker} -> Map.put(job, :worker, worker)
        :error -> job
      end
    end)
  end

  # The alert is worth more with the queues alone than not at all.
  defp lookup_workers(workers_by_id, ids) do
    workers_by_id.(ids)
  rescue
    exception ->
      Logger.error("Could not look up the workers of force-discarded jobs",
        error: LogFormat.reason(exception.__struct__)
      )

      %{}
  end

  defp job_ids(jobs) do
    ids = jobs |> Enum.map(& &1.id) |> Enum.sort()
    listed = ids |> Enum.take(@max_listed_job_ids) |> Enum.join(", ")

    case length(ids) - @max_listed_job_ids do
      more when more > 0 -> "#{listed} and #{more} more"
      _none -> listed
    end
  end

  defp result_reason({outcome, reason}) when outcome in [:discard, :cancel], do: reason
  defp result_reason(_bare_discard), do: nil

  defp expected?(worker, reason) do
    reported_at_source?(reason) or
      case Worker.from_string(worker) do
        {:ok, module} -> declared_expected?(module, reason)
        {:error, _unknown} -> false
      end
  end

  # The atom itself, or text a worker built from it. An OAuth error code alone
  # does not count: it may come from a call nothing has reported.
  defp reported_at_source?(:oauth_client_rejected), do: true

  defp reported_at_source?(reason) when is_binary(reason),
    do: "oauth_client_rejected" in BreakerOutcome.error_tokens(reason)

  defp reported_at_source?(_reason), do: false

  defp declared_expected?(module, reason) do
    function_exported?(module, :expected_outcome?, 1) and module.expected_outcome?(reason) == true
  rescue
    exception -> callback_failed(module, inspect(exception.__struct__))
  catch
    kind, _reason -> callback_failed(module, inspect(kind))
  end

  # Only a reason the worker returned can be an expected wait; a raise, a
  # timeout or a crash is always recorded.
  defp expected_retry?(worker, {:error, reason}) when not is_exception(reason) do
    reported_at_source?(reason) or
      case Worker.from_string(worker) do
        {:ok, module} -> declared_expected_retry?(module, reason)
        {:error, _unknown} -> false
      end
  end

  defp expected_retry?(_worker, _result), do: false

  defp declared_expected_retry?(module, reason) do
    function_exported?(module, :expected_retry?, 1) and module.expected_retry?(reason) == true
  rescue
    exception -> callback_failed(module, inspect(exception.__struct__))
  catch
    kind, _reason -> callback_failed(module, inspect(kind))
  end

  # A broken callback must not hide the outcome it was asked about.
  defp callback_failed(module, error) do
    Logger.error("Expected outcome check failed; recording the outcome",
      worker: LogFormat.reason(module),
      error: error
    )

    false
  end

  # A job cancelled by a shutdown is reported from outside its process, so
  # the job's context is passed along here too.
  defp record(%Oban.Job{worker: worker} = job, outcome, reason, raised_stacktrace) do
    exception = JobDiscardedError.exception({worker, outcome, reason})

    ErrorTracking.report_error(
      exception,
      stacktrace(worker, outcome, reason) ++ List.wrap(raised_stacktrace),
      Map.merge(job_context(job), %{
        job_outcome: Atom.to_string(outcome),
        job_reason: exception.reason
      })
    )
  end

  defp stacktrace(worker, outcome, reason) do
    file = String.to_charlist("#{outcome}: #{group_label(reason)}")
    [{worker_module(worker), :perform, 1, [file: file, line: 0]}]
  end

  # The part of the reason that names the failure, never the detail after it.
  # Masked, since it is stored as the error's source, which nothing rewrites.
  defp group_label(reason) when is_binary(reason) do
    reason
    |> String.split(": ", parts: 2)
    |> hd()
    |> normalise_values()
    |> String.slice(0, @max_label_length)
    |> ReasonScrubber.scrub()
  end

  defp group_label(reason) when is_atom(reason), do: inspect(reason)
  defp group_label(reason), do: HandledError.exception(reason).message

  defp normalise_values(text) do
    Enum.reduce(label_placeholders(), text, fn {pattern, placeholder}, acc ->
      Regex.replace(pattern, acc, placeholder)
    end)
  end

  # Variable values a reason may interpolate without a colon, replaced in the
  # error's group label so each value does not mint a new error. Most specific
  # first: a timestamp or UUID would otherwise be eaten as digit runs.
  # A function rather than an attribute: compiled regexes cannot be stored
  # in module attributes.
  defp label_placeholders do
    [
      {~r/\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2}(\.\d+)?)?(Z|[+-]\d{2}:?\d{2})?/, "<time>"},
      {~r/\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b/,
       "<uuid>"},
      {~r/\b(?=[0-9a-fA-F]*\d)(?=[0-9a-fA-F]*[a-fA-F])[0-9a-fA-F]{8,}\b/, "<hex>"},
      {~r/\d+/, "<n>"}
    ]
  end

  defp worker_module(worker) do
    case Worker.from_string(worker) do
      {:ok, module} -> module
      {:error, _reason} -> __MODULE__
    end
  end

  defp log_failure(error) do
    Logger.error("Failed to record a discarded or cancelled Oban job", error: error)
    :ok
  end
end
