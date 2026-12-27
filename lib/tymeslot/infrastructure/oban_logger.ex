defmodule Tymeslot.Infrastructure.ObanLogger do
  @moduledoc """
  Owns structured logging for Oban *job* and *plugin* telemetry events.

  Oban's own `attach_default_logger/1` has two shortcomings for our needs:

    * it logs every event, `job:exception` included, at a single level
      (`:info` by default), so failures and discards are buried among routine
      job logs; and
    * it cannot guarantee a `correlation_id` is attached, because `:telemetry`
      does not order handlers, so a separate metadata-setting handler may run
      *after* the default logger has already emitted `job:start`.

  This module instead owns the three job events directly. A single handler sets
  the job's `correlation_id` at job start (the enqueuer's, carried in the job's
  meta by `Tymeslot.Infrastructure.ObanEngine`, or a fresh one), and the
  `user_id` the job's args or meta name, as Logger metadata and error context
  (so every subsequent log line in the job process, and any exception it
  raises, is traceable, including the start line itself).

  Jobs run by the thousand every hour, so the level says whether a run is worth
  reading about:

    * `:debug` for every start, and for a success within five seconds;
    * `:info` for a slower success and for a snooze;
    * `:warning` for a job its worker discarded or cancelled, with the reason it
      gave, and for a failure that will be retried;
    * `:error` for a failure on the last attempt.

  A line carries the job's id, worker, queue and attempt, and the crontab
  expression of a scheduled one. The rest of the job's meta stays out of it: the
  correlation id and the user are Logger metadata already, and Oban's
  `cron_name` is a hash that appears nowhere in the crontab. Reasons and errors
  are masked by `LogFormat`, since a mail server's refusal often quotes the
  recipient's address.

  Plugin events are owned here for the same reason: the default logger would log
  them all at one level. Cron, Pruner and Lifeline each report a routine run
  every 30 to 60 seconds, which at `:info` drowns an idle instance's log, so a
  clean `plugin:stop` logs at `:debug`; one that reports an error logs at
  `:warning`, and `plugin:exception` at `:error`.

  The rare remaining events (notifier, peer, queue, stager) are still handled by
  Oban's default logger; see `Tymeslot.Application`.
  """

  alias Tymeslot.Infrastructure.CorrelationId
  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.ObanEngine

  require Logger

  @handler_id "tymeslot-oban-job-logger"

  @job_events [
    [:oban, :job, :start],
    [:oban, :job, :stop],
    [:oban, :job, :exception]
  ]

  @plugin_events [
    [:oban, :plugin, :stop],
    [:oban, :plugin, :exception]
  ]

  # :args is deliberately excluded — job args can carry secrets (password-reset
  # and verification URLs with live tokens) and PII (recipient emails), and the
  # metadata redactor cannot reach into the log message. Args are queryable in
  # the oban_jobs table via the logged job id when needed.
  @detail_keys [:attempt, :id, :max_attempts, :queue, :worker]

  # In microseconds, like the durations on the lines.
  @slow_job_duration 5_000_000

  @doc """
  Attaches the telemetry handler for Oban job and plugin events. Call once during
  startup.
  """
  @spec attach() :: :ok | {:error, :already_exists}
  def attach do
    :telemetry.attach_many(
      @handler_id,
      @job_events ++ @plugin_events,
      &__MODULE__.handle_event/4,
      []
    )
  end

  @doc false
  @spec handle_event([atom()], map(), map(), any()) :: :ok
  def handle_event([:oban, :job, event], measurements, metadata, _config) do
    do_handle(event, measurements, metadata)
  rescue
    exception -> log_handler_failure(:job, exception)
  end

  def handle_event([:oban, :plugin, event], measurements, metadata, _config) do
    do_handle_plugin(event, measurements, metadata)
  rescue
    exception -> log_handler_failure(:plugin, exception)
  end

  defp log_handler_failure(category, exception) do
    Logger.error("ObanLogger handler failed",
      event_category: category,
      error: LogFormat.text(Exception.message(exception))
    )

    :ok
  end

  defp do_handle(:start, _measurements, metadata) do
    context = job_context(metadata[:job])
    CorrelationId.put_in_process(context[:correlation_id])

    ErrorTracking.put_context(context)

    # ErrorTracker's Oban integration records the attempt but not the limit,
    # which an alert about a failing job needs to say how close it is to
    # giving up.
    ErrorTracker.set_context(max_attempts_context(metadata[:job]))

    log_job_event(:debug, "job:start", metadata, %{})
  end

  defp do_handle(:stop, measurements, metadata) do
    duration = convert(measurements[:duration])

    details = %{
      duration: duration,
      queue_time: convert(measurements[:queue_time]),
      state: metadata[:state]
    }

    log_job_event(
      stop_level(metadata[:state], duration),
      "job:stop",
      metadata,
      Map.merge(details, given_reason(metadata[:result]))
    )
  end

  defp do_handle(:exception, measurements, metadata) do
    log_job_event(exception_level(metadata[:state]), "job:exception", metadata, %{
      duration: convert(measurements[:duration]),
      queue_time: convert(measurements[:queue_time]),
      state: metadata[:state],
      error: LogFormat.banner(metadata[:kind], metadata[:reason], metadata[:stacktrace] || [])
    })
  end

  # A plugin without `format_logger_output/2` (the Stager, which runs every
  # second) has nothing to report on a clean run, so only its errors are logged,
  # as Oban's default logger does.
  defp do_handle_plugin(:stop, measurements, %{plugin: plugin} = metadata) do
    error = Map.get(metadata, :error)
    output = plugin_output(plugin, metadata)

    if error || output do
      log_plugin_event(
        if(error, do: :warning, else: :debug),
        "plugin:stop",
        plugin,
        Map.merge(output || %{}, %{
          duration: convert(measurements[:duration]),
          error: error && LogFormat.banner(:error, error)
        })
      )
    end

    :ok
  end

  defp do_handle_plugin(:exception, measurements, %{plugin: plugin} = metadata) do
    log_plugin_event(:error, "plugin:exception", plugin, %{
      duration: convert(measurements[:duration]),
      error:
        LogFormat.banner(
          metadata[:kind] || :error,
          metadata[:reason] || metadata[:error],
          metadata[:stacktrace] || []
        )
    })
  end

  defp do_handle_plugin(_event, _measurements, _metadata), do: :ok

  defp plugin_output(plugin, metadata) do
    if Code.ensure_loaded?(plugin) and function_exported?(plugin, :format_logger_output, 2),
      do: plugin.format_logger_output(metadata[:conf], metadata)
  end

  # The job carries on its enqueuer's correlation id, and the user its args or
  # its enqueuer name, so every log line and error of the job ties back to
  # the work that asked for it. A job nothing enqueued with an id (a cron
  # job, one inserted outside any request) gets a fresh one. Tagging the
  # job's process here covers every worker at once, before `perform/1` runs.
  defp job_context(%Oban.Job{} = job) do
    Keyword.put_new_lazy(
      ObanEngine.inherited_context(job),
      :correlation_id,
      &CorrelationId.generate/0
    )
  end

  defp job_context(_job), do: [correlation_id: CorrelationId.generate()]

  defp max_attempts_context(%Oban.Job{max_attempts: max_attempts}),
    do: %{"job.max_attempts" => max_attempts}

  defp max_attempts_context(_job), do: %{}

  defp stop_level(state, _duration) when state in [:discard, :cancelled], do: :warning
  defp stop_level(:success, duration) when duration < @slow_job_duration, do: :debug
  defp stop_level(_state, _duration), do: :info

  defp given_reason({outcome, reason}) when outcome in [:discard, :cancel],
    do: %{reason: LogFormat.reason(reason)}

  defp given_reason(_result), do: %{}

  # A job that can still retry logs at :warning; a terminal failure (discarded,
  # cancelled) logs at :error so it stands out and can be alerted on.
  defp exception_level(:failure), do: :warning
  defp exception_level(_state), do: :error

  defp log_job_event(level, event, metadata, extra) do
    Logger.log(
      level,
      fn ->
        job = Map.get(metadata, :job, %{})

        job
        |> Map.take(@detail_keys)
        |> Map.merge(schedule(job))
        |> Map.merge(extra)
        |> Map.put(:event, event)
      end,
      domain: [:oban]
    )
  end

  defp schedule(%{meta: %{"cron_expr" => expression}}), do: %{cron_expr: expression}
  defp schedule(_job), do: %{}

  defp log_plugin_event(level, event, plugin, details) do
    Logger.log(
      level,
      fn ->
        details
        |> Map.reject(fn {_key, value} -> is_nil(value) end)
        |> Map.merge(%{event: event, plugin: inspect(plugin)})
      end,
      domain: [:oban]
    )
  end

  defp convert(nil), do: nil
  defp convert(value), do: System.convert_time_unit(value, :native, :microsecond)
end
