defmodule Tymeslot.Infrastructure.Logging.FileSink do
  @moduledoc """
  Adds a rotating-file handler to `:logger` so structured JSON logs survive
  past stdout. Purely additive — the default stdout handler continues to
  emit the same stream platform dashboards (Cloudron, `docker logs`, ...)
  rely on, so no operator-facing behaviour is removed.

  Configured via env vars (all optional):

  | Var | Default | Notes |
  |-----|---------|-------|
  | `LOG_FILE_PATH` | `/app/data/logs/app.log` on cloudron (`DEPLOYMENT_TYPE` of `cloudron` or the legacy `main`), unset elsewhere | Sink stays disabled when both this and the cloudron default resolve to nil |
  | `LOG_FILE_MAX_BYTES` | `10_000_000` (10 MB) | Per file before rotation |
  | `LOG_FILE_MAX_FILES` | `30` | Rotated files kept (≈30 days at typical volumes) |

  Rotated files are gzipped on rotation — `app.log.0.gz`, `app.log.1.gz`, ...
  Total disk use is bounded at `LOG_FILE_MAX_BYTES * (LOG_FILE_MAX_FILES + 1)`,
  i.e. ≈310 MB at the defaults.

  ## Bursts

  A sync of several calendars writes hundreds of lines within a second, so the
  sink has no limit per second and queues up to `@sync_mode_qlen` lines. Past
  that, a process that logs waits until its own line is written, which holds
  the queue to about one more line for each process logging at once. A queue
  that reaches `@flush_qlen` even so is flushed.

  A flush is the only way a line is lost, and it leaves its count in the file
  itself, as a line like `Handler :tymeslot_file_sink flushed 5000 log events`.
  The event being handled when the flush starts is lost too and not counted.
  Erlang's other two ways of shedding load leave no count at all, which is why
  the sink uses neither: a burst limit, and the drop mode that sits between
  waiting and flushing (`drop_mode_qlen` equals `flush_qlen`, so the queue is
  never in between).
  """

  require Logger

  alias LoggerJSON.Formatters.Basic, as: BasicFormatter
  alias Tymeslot.AppEnv
  alias Tymeslot.Infrastructure.DeploymentType
  alias Tymeslot.Infrastructure.Logging.LogFormat

  @handler_id :tymeslot_file_sink

  # In queued lines, at about half a kilobyte each: 10 MB at the most.
  @sync_mode_qlen 1_000
  @flush_qlen 20_000

  @doc """
  Resolves config from env vars and installs the rotating-file handler.

  Returns `:ok` (handler installed or sink intentionally disabled) or
  `{:error, reason}` when the configured directory cannot be created.
  Idempotent — safe to call on application restart inside the same BEAM.
  """
  @spec attach() :: :ok | {:error, term()}
  def attach do
    case resolve_path() do
      nil -> :ok
      path -> do_attach(path)
    end
  end

  @doc """
  Removes the handler if installed. Used by tests.
  """
  @spec detach() :: :ok
  def detach do
    _previous = :logger.remove_handler(@handler_id)
    :ok
  end

  @doc """
  Returns the handler id so tests can inspect `:logger.get_handler_config/1`.
  """
  @spec handler_id() :: atom()
  def handler_id, do: @handler_id

  defp resolve_path do
    case AppEnv.get_system_env("LOG_FILE_PATH") do
      nil -> cloudron_default_path()
      "" -> nil
      path -> path
    end
  end

  defp cloudron_default_path do
    if DeploymentType.current() == "cloudron" do
      AppEnv.get_env(:tymeslot, :cloudron_log_file_path, "/app/data/logs/app.log")
    end
  end

  defp do_attach(path) do
    dir = Path.dirname(path)

    case File.mkdir_p(dir) do
      :ok ->
        install_handler(path)

      {:error, reason} = error ->
        Logger.warning("File log sink disabled: cannot create log directory",
          path: dir,
          reason: LogFormat.reason(reason)
        )

        error
    end
  end

  defp install_handler(path) do
    config = %{
      config: %{
        file: String.to_charlist(path),
        max_no_bytes: integer_env("LOG_FILE_MAX_BYTES", 10_000_000),
        max_no_files: integer_env("LOG_FILE_MAX_FILES", 30),
        compress_on_rotate: true,
        file_check: 5_000,
        burst_limit_enable: false,
        sync_mode_qlen: @sync_mode_qlen,
        drop_mode_qlen: @flush_qlen,
        flush_qlen: @flush_qlen,
        # Failure-mode contract: under sustained overload, flush messages,
        # never kill the handler. A dead file sink loses logs forever (until
        # the next reattach); a flushing one loses a burst and recovers.
        overload_kill_enable: false
      },
      formatter: BasicFormatter.new(metadata: {:all_except, [:conn, :socket, :mfa, :pid, :gl]})
    }

    _previous = :logger.remove_handler(@handler_id)

    case :logger.add_handler(@handler_id, :logger_std_h, config) do
      :ok ->
        Logger.info("File log sink active",
          path: path,
          max_no_bytes: config.config.max_no_bytes,
          max_no_files: config.config.max_no_files
        )

        :ok

      {:error, reason} = error ->
        Logger.warning("File log sink could not be installed", reason: LogFormat.reason(reason))
        error
    end
  end

  defp integer_env(var, default) do
    case AppEnv.get_system_env(var) do
      nil ->
        default

      str ->
        case Integer.parse(str) do
          {n, ""} when n > 0 -> n
          _other -> default
        end
    end
  end
end
