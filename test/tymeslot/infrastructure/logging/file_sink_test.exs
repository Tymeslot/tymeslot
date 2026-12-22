defmodule Tymeslot.Infrastructure.Logging.FileSinkTest do
  # async: false — the test mutates the global :logger handler list and
  # process env vars; running concurrently with other logger-touching tests
  # would race.
  use ExUnit.Case, async: false

  @moduletag :infrastructure
  @moduletag sync: [:system_env, :app_env, :file_system, :logger]

  require Logger
  alias Tymeslot.Infrastructure.Logging.FileSink
  alias Tymeslot.Test.LogCapture

  setup do
    original = System.get_env("LOG_FILE_PATH")
    original_deployment = System.get_env("DEPLOYMENT_TYPE")

    on_exit(fn ->
      FileSink.detach()
      restore_env("LOG_FILE_PATH", original)
      restore_env("DEPLOYMENT_TYPE", original_deployment)
    end)

    :ok
  end

  describe "attach/0" do
    test "is a no-op when LOG_FILE_PATH is unset and not on cloudron" do
      System.delete_env("LOG_FILE_PATH")
      System.delete_env("DEPLOYMENT_TYPE")

      assert :ok = FileSink.attach()
      assert {:error, {:not_found, _id}} = :logger.get_handler_config(FileSink.handler_id())
    end

    test "is a no-op when LOG_FILE_PATH is the empty string" do
      System.put_env("LOG_FILE_PATH", "")
      System.delete_env("DEPLOYMENT_TYPE")

      assert :ok = FileSink.attach()
      assert {:error, {:not_found, _id}} = :logger.get_handler_config(FileSink.handler_id())
    end

    test "installs a logger_std_h handler when LOG_FILE_PATH is set" do
      tmp =
        Path.join(System.tmp_dir!(), "tymeslot_file_sink_#{System.unique_integer([:positive])}")

      log_path = Path.join(tmp, "app.log")
      System.put_env("LOG_FILE_PATH", log_path)
      on_exit(fn -> File.rm_rf!(tmp) end)

      assert :ok = FileSink.attach()

      assert {:ok, %{module: :logger_std_h, config: cfg}} =
               :logger.get_handler_config(FileSink.handler_id())

      assert cfg.file == String.to_charlist(log_path)
      assert cfg.compress_on_rotate == true
      assert is_integer(cfg.max_no_bytes) and cfg.max_no_bytes > 0
      assert is_integer(cfg.max_no_files) and cfg.max_no_files > 0
      # Flush on overload, never kill the handler: see file_sink.ex contract.
      assert cfg.overload_kill_enable == false
      assert File.dir?(tmp), "log directory should be created"
    end

    test "honours LOG_FILE_MAX_BYTES and LOG_FILE_MAX_FILES env vars" do
      tmp =
        Path.join(System.tmp_dir!(), "tymeslot_file_sink_#{System.unique_integer([:positive])}")

      log_path = Path.join(tmp, "app.log")
      System.put_env("LOG_FILE_PATH", log_path)
      System.put_env("LOG_FILE_MAX_BYTES", "1234567")
      System.put_env("LOG_FILE_MAX_FILES", "7")

      on_exit(fn ->
        File.rm_rf!(tmp)
        System.delete_env("LOG_FILE_MAX_BYTES")
        System.delete_env("LOG_FILE_MAX_FILES")
      end)

      assert :ok = FileSink.attach()
      assert {:ok, %{config: cfg}} = :logger.get_handler_config(FileSink.handler_id())
      assert cfg.max_no_bytes == 1_234_567
      assert cfg.max_no_files == 7
    end

    test "falls back to defaults when env vars are not positive integers" do
      tmp =
        Path.join(System.tmp_dir!(), "tymeslot_file_sink_#{System.unique_integer([:positive])}")

      log_path = Path.join(tmp, "app.log")
      System.put_env("LOG_FILE_PATH", log_path)
      System.put_env("LOG_FILE_MAX_BYTES", "not-a-number")
      System.put_env("LOG_FILE_MAX_FILES", "0")

      on_exit(fn ->
        File.rm_rf!(tmp)
        System.delete_env("LOG_FILE_MAX_BYTES")
        System.delete_env("LOG_FILE_MAX_FILES")
      end)

      assert :ok = FileSink.attach()
      assert {:ok, %{config: cfg}} = :logger.get_handler_config(FileSink.handler_id())
      assert cfg.max_no_bytes == 10_000_000
      assert cfg.max_no_files == 30
    end

    test "is idempotent — repeated calls reinstall the handler cleanly" do
      tmp =
        Path.join(System.tmp_dir!(), "tymeslot_file_sink_#{System.unique_integer([:positive])}")

      log_path = Path.join(tmp, "app.log")
      System.put_env("LOG_FILE_PATH", log_path)
      on_exit(fn -> File.rm_rf!(tmp) end)

      assert :ok = FileSink.attach()
      assert :ok = FileSink.attach()
      assert {:ok, _config} = :logger.get_handler_config(FileSink.handler_id())
    end

    test "writes log output to the configured file" do
      tmp =
        Path.join(System.tmp_dir!(), "tymeslot_file_sink_#{System.unique_integer([:positive])}")

      log_path = Path.join(tmp, "app.log")
      System.put_env("LOG_FILE_PATH", log_path)
      on_exit(fn -> File.rm_rf!(tmp) end)

      assert :ok = FileSink.attach()

      Logger.error("file sink probe", probe_id: "abc-123")
      :logger_std_h.filesync(FileSink.handler_id())

      contents = File.read!(log_path)
      assert contents =~ "file sink probe"
      assert contents =~ "abc-123"
    end

    test "returns {:error, _} and leaves handler uninstalled when the cloudron default path directory cannot be created" do
      System.put_env("DEPLOYMENT_TYPE", "cloudron")
      System.delete_env("LOG_FILE_PATH")
      # The real default, /app/data/logs, can be created on a machine whose
      # /app/data is writable, so point the default somewhere that never is.
      Application.put_env(:tymeslot, :cloudron_log_file_path, "/proc/impossible/app.log")
      on_exit(fn -> Application.delete_env(:tymeslot, :cloudron_log_file_path) end)

      assert {:error, _reason} = FileSink.attach()
      assert {:error, {:not_found, _id}} = :logger.get_handler_config(FileSink.handler_id())
    end

    test "treats the legacy DEPLOYMENT_TYPE=main as cloudron and targets the cloudron default path" do
      # `main` is the legacy spelling of `cloudron` that config/runtime.exs
      # still accepts; an instance on it must get the same persistent log file.
      # The cloudron default is pointed at a temporary path, so the handler's
      # file proves the sink resolved that default rather than staying disabled.
      tmp =
        Path.join(System.tmp_dir!(), "tymeslot_file_sink_#{System.unique_integer([:positive])}")

      log_path = Path.join(tmp, "app.log")
      System.put_env("DEPLOYMENT_TYPE", "main")
      System.delete_env("LOG_FILE_PATH")
      Application.put_env(:tymeslot, :cloudron_log_file_path, log_path)

      on_exit(fn ->
        Application.delete_env(:tymeslot, :cloudron_log_file_path)
        File.rm_rf!(tmp)
      end)

      assert :ok = FileSink.attach()

      assert {:ok, %{config: cfg}} = :logger.get_handler_config(FileSink.handler_id())
      assert cfg.file == String.to_charlist(log_path)
    end

    test "stays disabled for any other DEPLOYMENT_TYPE without LOG_FILE_PATH" do
      System.put_env("DEPLOYMENT_TYPE", "railway")
      System.delete_env("LOG_FILE_PATH")

      assert :ok = FileSink.attach()
      assert {:error, {:not_found, _id}} = :logger.get_handler_config(FileSink.handler_id())
    end

    test "returns {:error, _} and leaves handler uninstalled when the log directory cannot be created" do
      System.put_env("LOG_FILE_PATH", "/proc/impossible/app.log")

      assert {:error, _reason} = FileSink.attach()
      assert {:error, {:not_found, _id}} = :logger.get_handler_config(FileSink.handler_id())
    end
  end

  test "a line names its source file only from warning up" do
    tmp =
      Path.join(System.tmp_dir!(), "tymeslot_file_sink_#{System.unique_integer([:positive])}")

    log_path = Path.join(tmp, "app.log")
    System.put_env("LOG_FILE_PATH", log_path)
    on_exit(fn -> File.rm_rf!(tmp) end)
    :ok = FileSink.attach()

    LogCapture.with_capture([logger_level: :info], fn ->
      Logger.info("routine probe", probe_id: "abc-123")
      Logger.warning("problem probe", probe_id: "abc-123")
    end)

    assert [routine] = lines(log_path, "routine probe")
    assert Jason.decode!(routine)["metadata"] == %{"probe_id" => "abc-123"}

    assert [problem] = lines(log_path, "problem probe")

    assert %{"probe_id" => "abc-123", "file" => file, "line" => line} =
             metadata = Jason.decode!(problem)["metadata"]

    assert file =~ "file_sink_test.exs"
    assert is_integer(line)
    assert map_size(metadata) == 3
  end

  describe "a burst of lines" do
    @describetag :capture_log

    setup do
      tmp =
        Path.join(System.tmp_dir!(), "tymeslot_file_sink_#{System.unique_integer([:positive])}")

      log_path = Path.join(tmp, "app.log")
      System.put_env("LOG_FILE_PATH", log_path)
      on_exit(fn -> File.rm_rf!(tmp) end)

      :ok = FileSink.attach()
      %{log_path: log_path}
    end

    test "is written whole", %{log_path: log_path} do
      for n <- 1..1_000, do: Logger.error("burst probe", probe: n)

      assert length(lines(log_path, "burst probe")) == 1_000
    end

    test "too large to queue is flushed, and the file says how much was lost",
         %{log_path: log_path} do
      {:ok, handler} = :logger.get_handler_config(FileSink.handler_id())
      pid = Process.whereis(:logger_std_h_tymeslot_file_sink)
      handler = put_in(handler, [:config, :olp], :logger_olp.get_ref(pid))

      # Lines pile up as they would behind a disk that has stalled. Given to
      # the handler directly, since the console would print every one of them.
      written = 25_000
      event = %{level: :error, msg: {:string, "stalled probe"}, meta: %{time: 0}}

      :sys.suspend(pid)
      for _line <- 1..written, do: :logger_std_h.log(event, handler)
      :sys.resume(pid)

      kept = length(lines(log_path, "stalled probe"))
      notices = lines(log_path, "Handler :tymeslot_file_sink flushed")
      flushed = Enum.sum_by(notices, &flushed_count/1)

      assert notices != []
      assert kept > 0
      # Each flush also loses the event it interrupted.
      assert kept + flushed + length(notices) == written
      assert Process.alive?(pid)
    end
  end

  describe "detach/0" do
    test "removes the handler if installed" do
      tmp =
        Path.join(System.tmp_dir!(), "tymeslot_file_sink_#{System.unique_integer([:positive])}")

      log_path = Path.join(tmp, "app.log")
      System.put_env("LOG_FILE_PATH", log_path)
      on_exit(fn -> File.rm_rf!(tmp) end)

      :ok = FileSink.attach()
      assert :ok = FileSink.detach()
      assert {:error, {:not_found, _id}} = :logger.get_handler_config(FileSink.handler_id())
    end

    test "is safe to call when no handler is installed" do
      assert :ok = FileSink.detach()
      assert :ok = FileSink.detach()
    end
  end

  defp lines(log_path, text) do
    :ok = :logger_std_h.filesync(FileSink.handler_id())

    log_path
    |> File.stream!()
    |> Enum.filter(&(&1 =~ text))
  end

  defp flushed_count(notice) do
    [_match, count] = Regex.run(~r/flushed (\d+) log events/, notice)
    String.to_integer(count)
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)
end
