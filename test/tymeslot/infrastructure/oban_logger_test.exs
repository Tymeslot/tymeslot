defmodule Tymeslot.Infrastructure.ObanLoggerTest do
  @moduledoc false

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  @moduletag :infrastructure

  alias Ecto.UUID
  alias Oban.Config
  alias Tymeslot.Infrastructure.CorrelationId
  alias Tymeslot.Infrastructure.ObanLogger
  alias Tymeslot.Test.LogCapture

  defmodule CrashingPlugin do
    @moduledoc false

    @spec format_logger_output(Config.t(), map()) :: no_return()
    def format_logger_output(_conf, _metadata), do: raise("no output for jane.doe@example.com")
  end

  # Runs job:start in a fresh process, as Oban does, and returns the user_id
  # it left in Logger metadata and in the ErrorTracker context.
  defp start_context(job) do
    Task.await(
      Task.async(fn ->
        ObanLogger.handle_event([:oban, :job, :start], %{system_time: 0}, %{job: job}, [])
        {Logger.metadata()[:user_id], ErrorTracker.get_context()["user_id"]}
      end)
    )
  end

  defp job do
    %Oban.Job{
      id: 123,
      args: %{"foo" => "bar"},
      queue: "default",
      worker: "MyApp.SomeWorker",
      attempt: 1,
      max_attempts: 3,
      meta: %{},
      tags: []
    }
  end

  describe "handle_event/4 - correlation_id on job:start" do
    test "sets correlation_id in process dict and Logger metadata" do
      result =
        Task.await(
          Task.async(fn ->
            ObanLogger.handle_event(
              [:oban, :job, :start],
              %{system_time: 0},
              %{job: job()},
              []
            )

            {CorrelationId.get_from_process(), Logger.metadata()[:correlation_id]}
          end)
        )

      {process_id, logger_id} = result

      assert {:ok, ^process_id} = UUID.cast(process_id)
      assert process_id == logger_id
    end

    test "generates a unique correlation_id per invocation" do
      ids =
        for _i <- 1..10 do
          Task.await(
            Task.async(fn ->
              ObanLogger.handle_event([:oban, :job, :start], %{system_time: 0}, %{job: job()}, [])
              CorrelationId.get_from_process()
            end)
          )
        end

      assert length(Enum.uniq(ids)) == 10
    end
  end

  describe "handle_event/4 - user_id on job:start" do
    test "tags the job with the user its args name, as Logger metadata and error context" do
      for {key, user_id} <- [{"user_id", 41}, {"organizer_user_id", 42}] do
        job = %{job() | args: %{key => user_id}}

        assert start_context(job) == {user_id, user_id}
      end
    end

    test "sets no user_id for a job whose args name no user" do
      assert start_context(job()) == {nil, nil}
    end

    test "falls back to the user its enqueuer named in meta" do
      assert start_context(%{job() | meta: %{"user_id" => 7}}) == {7, 7}
    end

    test "prefers the user its args name over the one in meta" do
      job = %{job() | args: %{"user_id" => 9}, meta: %{"user_id" => 7}}

      assert start_context(job) == {9, 9}
    end
  end

  describe "handle_event/4 - correlation_id inherited from the enqueuer" do
    defp start_correlation_id(job) do
      Task.await(
        Task.async(fn ->
          ObanLogger.handle_event([:oban, :job, :start], %{system_time: 0}, %{job: job}, [])

          {CorrelationId.get_from_process(), Logger.metadata()[:correlation_id],
           ErrorTracker.get_context()["correlation_id"]}
        end)
      )
    end

    test "restores the correlation id the job's meta carries" do
      job = %{job() | meta: %{"correlation_id" => "abc12345"}}

      assert start_correlation_id(job) == {"abc12345", "abc12345", "abc12345"}
    end

    test "replaces an invalid correlation id in meta with a fresh one" do
      job = %{job() | meta: %{"correlation_id" => "bad id\n"}}

      {correlation_id, correlation_id, correlation_id} = start_correlation_id(job)

      assert correlation_id != "bad id\n"
      assert CorrelationId.valid?(correlation_id)
    end
  end

  describe "handle_event/4 - job lines" do
    setup do
      # The test env logger level is :warning; let this module's :debug lines
      # through so a test can tell which level each event used.
      :ok = Logger.put_module_level(ObanLogger, :debug)
      on_exit(fn -> Logger.delete_module_level(ObanLogger) end)
      LogCapture.attach(scope: :test)
    end

    test "logs a start at :debug" do
      assert {:debug, %{event: "job:start"}} = job_line(:start, %{job: job()})
    end

    test "logs a success at :debug, or at :info from five seconds" do
      success = %{job: job(), state: :success, result: :ok}

      assert {:debug, %{event: "job:stop", state: :success, duration: 4_999_000}} =
               job_line(:stop, success, 4_999)

      assert {:info, %{state: :success, duration: 5_000_000}} = job_line(:stop, success, 5_000)
    end

    test "logs a snooze at :info" do
      metadata = %{job: job(), state: :snoozed, result: {:snooze, 60}}

      assert {:info, %{event: "job:stop", state: :snoozed}} = job_line(:stop, metadata)
    end

    test "logs a discard and a cancellation at :warning, with the masked reason" do
      reason = {:rejected, "jane.doe@example.com", %{"access_token" => "secret-token-123"}}

      for {state, result} <- [discard: {:discard, reason}, cancelled: {:cancel, reason}] do
        assert {:warning, %{event: "job:stop", state: ^state, reason: logged}} =
                 job_line(:stop, %{job: job(), state: state, result: result})

        assert logged =~ ":rejected"
        refute logged =~ "jane.doe@example.com"
        refute logged =~ "secret-token-123"
      end
    end

    test "masks the address and the credential a failure quotes" do
      message = "550 no mailbox jane.doe@example.com, Bearer secret-token-123"

      for state <- [:failure, :discard] do
        assert {_level, %{event: "job:exception", state: ^state, error: logged}} =
                 job_line(:exception, %{
                   job: job(),
                   state: state,
                   kind: :error,
                   reason: %RuntimeError{message: message},
                   stacktrace: []
                 })

        assert logged ==
                 "** (RuntimeError) 550 no mailbox j***@example.com, Bearer [REDACTED]"
      end
    end

    test "logs a discard that gave no reason at :warning" do
      assert {:warning, %{state: :discard} = line} =
               job_line(:stop, %{job: job(), state: :discard, result: :discard})

      refute Map.has_key?(line, :reason)
    end

    test "names a scheduled job by its crontab expression" do
      meta = %{
        "cron" => true,
        "cron_expr" => "*/15 * * * *",
        "cron_name" => "45268258",
        "cron_tz" => "Etc/UTC"
      }

      assert {_level, %{cron_expr: "*/15 * * * *", worker: "MyApp.SomeWorker"} = line} =
               job_line(:start, %{job: %{job() | meta: meta}})

      refute inspect(line) =~ "45268258"
    end

    test "carries the job's identity and none of its meta or tags" do
      job = %{job() | meta: %{"correlation_id" => "abc12345"}, tags: ["nightly"]}

      assert job_line(:start, %{job: job}) ==
               {:debug,
                %{
                  event: "job:start",
                  id: 123,
                  worker: "MyApp.SomeWorker",
                  queue: "default",
                  attempt: 1,
                  max_attempts: 3
                }}
    end
  end

  describe "handle_event/4 - job:exception level" do
    test "logs a retryable failure at :warning, not :error" do
      meta = %{job: job(), state: :failure, kind: :error, reason: %RuntimeError{message: "boom"}}

      at_error =
        capture_log([level: :error], fn ->
          ObanLogger.handle_event([:oban, :job, :exception], measurements(), meta, [])
        end)

      at_warning =
        capture_log([level: :warning], fn ->
          ObanLogger.handle_event([:oban, :job, :exception], measurements(), meta, [])
        end)

      # Assert ObanLogger did not emit its own message at :error level. We can't
      # assert the whole capture is empty: capture_log is VM-global, so under
      # concurrent async tests it also picks up unrelated error logs from other
      # tests (e.g. circuit breakers tripping).
      refute at_error =~ "job:exception"
      assert at_warning =~ "job:exception"
    end

    test "logs a terminal failure at :error" do
      meta = %{job: job(), state: :discard, kind: :error, reason: %RuntimeError{message: "boom"}}

      at_error =
        capture_log([level: :error], fn ->
          ObanLogger.handle_event([:oban, :job, :exception], measurements(), meta, [])
        end)

      assert at_error =~ "job:exception"
    end
  end

  describe "handle_event/4 - sensitive args" do
    setup do
      # The test env logger level is :warning, which would drop the :debug
      # start/stop lines before capture_log sees them.
      :ok = Logger.put_module_level(ObanLogger, :debug)
      on_exit(fn -> Logger.delete_module_level(ObanLogger) end)
    end

    test "never includes job args in log output" do
      secret_job = %{
        job()
        | args: %{"reset_url" => "https://example.com/reset-password/secret-token-123"}
      }

      for {event, meta} <- [
            {:start, %{job: secret_job}},
            {:stop, %{job: secret_job, state: :success}},
            {:exception,
             %{
               job: secret_job,
               state: :discard,
               kind: :error,
               reason: %RuntimeError{message: "boom"}
             }}
          ] do
        output =
          capture_log([level: :debug], fn ->
            ObanLogger.handle_event(
              [:oban, :job, event],
              %{system_time: 0, duration: 1000, queue_time: 500},
              meta,
              []
            )
          end)

        assert output =~ "job:#{event}"
        refute output =~ "secret-token-123"
        refute output =~ "reset_url"
      end
    end
  end

  describe "handle_event/4 - plugin event levels" do
    setup do
      # The test env logger level is :warning; let this module's :debug lines
      # through so a test can tell which level each event used.
      :ok = Logger.put_module_level(ObanLogger, :debug)
      on_exit(fn -> Logger.delete_module_level(ObanLogger) end)
      LogCapture.attach(scope: :test)
    end

    test "logs a clean plugin run at :debug, with the plugin's own output" do
      plugin_event(:stop, %{plugin: Oban.Pruner, pruned_count: 2, pruned_jobs: []})

      assert [%{level: :debug} = event] = drain_plugin_events()
      assert %{event: "plugin:stop", plugin: "Oban.Pruner", pruned_count: 2} = report(event)
    end

    test "logs a plugin run that reports an error at :warning" do
      plugin_event(:stop, %{plugin: Oban.Pruner, pruned_count: 0, error: :timeout})

      assert [%{level: :warning} = event] = drain_plugin_events()
      assert report(event).error =~ "timeout"
    end

    test "logs a plugin exception at :error" do
      plugin_event(:exception, %{
        plugin: Oban.Pruner,
        kind: :error,
        reason: %RuntimeError{message: "pruner crashed"},
        stacktrace: []
      })

      assert [%{level: :error} = event] = drain_plugin_events()
      assert report(event).error =~ "pruner crashed"
    end

    test "masks the address a plugin's error quotes" do
      error = %RuntimeError{message: "row jane.doe@example.com"}

      plugin_event(:stop, %{plugin: Oban.Pruner, pruned_count: 0, error: error})
      plugin_event(:exception, %{plugin: Oban.Pruner, kind: :error, reason: error})

      assert [stopped, crashed] = drain_plugin_events()
      assert report(stopped).error == "** (RuntimeError) row j***@example.com"
      assert report(crashed).error == "** (RuntimeError) row j***@example.com"
    end

    test "masks the address quoted by a crash of the handler itself" do
      plugin_event(:stop, %{plugin: CrashingPlugin})

      assert %{meta: %{error: error}} = LogCapture.await_log("ObanLogger handler failed")
      assert error == "no output for j***@example.com"
    end

    test "logs nothing for a clean run of a plugin with no output to report" do
      plugin_event(:stop, %{plugin: Oban.Stager, staged_count: 0, staged_jobs: []})

      assert drain_plugin_events() == []
    end
  end

  describe "handle_event/4 - resilience" do
    test "never raises even on malformed telemetry payloads" do
      capture_log(fn ->
        assert :ok = ObanLogger.handle_event([:oban, :job, :start], %{}, %{}, [])
        assert :ok = ObanLogger.handle_event([:oban, :job, :stop], %{}, %{}, [])
        assert :ok = ObanLogger.handle_event([:oban, :job, :exception], %{}, %{}, [])
        assert :ok = ObanLogger.handle_event([:oban, :plugin, :stop], %{}, %{}, [])
        assert :ok = ObanLogger.handle_event([:oban, :plugin, :exception], %{}, %{}, [])
      end)
    end
  end

  defp measurements, do: %{duration: 1000, queue_time: 500}

  defp plugin_event(event, metadata) do
    ObanLogger.handle_event(
      [:oban, :plugin, event],
      %{duration: 1000},
      Map.put(metadata, :conf, Config.new(repo: Tymeslot.Repo)),
      []
    )
  end

  defp drain_plugin_events do
    Enum.filter(LogCapture.drain(), &match?(%{msg: {:report, %{plugin: _name}}}, &1))
  end

  # The level and the fields of the one line a job event logs.
  defp job_line(event, metadata, duration_ms \\ 20) do
    duration = System.convert_time_unit(duration_ms, :millisecond, :native)

    Task.await(
      Task.async(fn ->
        ObanLogger.handle_event(
          [:oban, :job, event],
          %{system_time: 0, duration: duration, queue_time: 0},
          metadata,
          []
        )
      end)
    )

    assert [%{level: level} = logged] = LogCapture.drain()
    {level, report(logged)}
  end

  defp report(%{msg: {:report, report}}), do: report
end
