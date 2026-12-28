defmodule Tymeslot.Infrastructure.TasksTest do
  @moduledoc false

  # async: false: the crash tests switch ErrorTracker on and install the
  # CrashReporter's `:logger` handler, both global.
  use Tymeslot.DataCase, async: false

  @moduletag :infrastructure
  @moduletag sync: [:telemetry, :app_env]

  import Tymeslot.ConfigTestHelpers

  alias ExUnit.CaptureLog
  alias Tymeslot.AddressForm
  alias Tymeslot.Infrastructure.CrashReporter
  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.Infrastructure.Tasks

  @telemetry_handler "tasks-test-occurrences"

  @doc false
  @spec forward_occurrence([atom()], map(), map(), pid()) :: :ok
  def forward_occurrence(_event, _measurements, %{occurrence: occurrence}, test_pid) do
    send(test_pid, {:occurrence_recorded, occurrence})
    :ok
  end

  # What a task sees: the three keys in Logger metadata, and the same keys and
  # the caller's other ErrorTracker context in its own.
  defp observed_context do
    tracker = ErrorTracking.current_context()

    %{
      logger: Keyword.take(Logger.metadata(), [:correlation_id, :user_id, :request_id]),
      tracker: Map.take(tracker, ["correlation_id", "user_id", "request_id", "request.path"])
    }
  end

  @expected %{
    logger: [correlation_id: "abc12345", user_id: 7, request_id: "req12345"],
    tracker: %{
      "correlation_id" => "abc12345",
      "user_id" => 7,
      "request_id" => "req12345",
      "request.path" => "/dashboard"
    }
  }

  setup do
    ErrorTracking.put_context(correlation_id: "abc12345", user_id: 7, request_id: "req12345")
    ErrorTracker.set_context(%{"request.path" => "/dashboard"})
    :ok
  end

  defp sorted(%{logger: logger} = context), do: %{context | logger: Enum.sort(logger)}

  describe "the task keeps its caller's form of address" do
    test "a supervised task keeps the caller's form" do
      AddressForm.put(:informal)

      task = Tasks.async(Tymeslot.TaskSupervisor, &AddressForm.current/0)

      assert Task.await(task) == :informal
    end

    test "a function run elsewhere for a caller with no form runs with none" do
      fun = Tasks.with_context(&AddressForm.current/0)

      server =
        Task.async(fn ->
          AddressForm.put(:formal)
          fun.()
        end)

      assert Task.await(server) == nil
    end
  end

  describe "the task runs with its caller's context" do
    test "async/1" do
      assert sorted(Task.await(Tasks.async(&observed_context/0))) == sorted(@expected)
    end

    test "async/2 under a supervisor" do
      task = Tasks.async(Tymeslot.TaskSupervisor, &observed_context/0)

      assert sorted(Task.await(task)) == sorted(@expected)
    end

    test "async_nolink/2" do
      task = Tasks.async_nolink(Tymeslot.TaskSupervisor, &observed_context/0)

      assert sorted(Task.await(task)) == sorted(@expected)
    end

    test "start_child/2" do
      test_pid = self()

      {:ok, _pid} =
        Tasks.start_child(Tymeslot.TaskSupervisor, fn ->
          send(test_pid, {:context, observed_context()})
        end)

      assert_receive {:context, context}
      assert sorted(context) == sorted(@expected)
    end

    test "start/1" do
      test_pid = self()

      {:ok, _pid} = Tasks.start(fn -> send(test_pid, {:context, observed_context()}) end)

      assert_receive {:context, context}
      assert sorted(context) == sorted(@expected)
    end

    test "with_context/1, in a process spawned by something else" do
      test_pid = self()
      fun = Tasks.with_context(fn -> send(test_pid, {:context, observed_context()}) end)

      spawn(fun)

      assert_receive {:context, context}
      assert sorted(context) == sorted(@expected)
    end

    test "async_stream/3, in every task" do
      contexts =
        [1, 2] |> Tasks.async_stream(fn _n -> sorted(observed_context()) end) |> Enum.to_list()

      assert contexts == [ok: sorted(@expected), ok: sorted(@expected)]
    end

    test "async_stream_nolink/4, in every task" do
      contexts =
        Tymeslot.TaskSupervisor
        |> Tasks.async_stream_nolink([1, 2], fn _n -> sorted(observed_context()) end)
        |> Enum.to_list()

      assert contexts == [ok: sorted(@expected), ok: sorted(@expected)]
    end
  end

  describe "the task runs in its caller's locale" do
    test "with_context/1, as a LiveView's start_async uses it" do
      Gettext.put_locale(TymeslotWeb.Gettext, "de")
      fun = Tasks.with_context(fn -> Gettext.get_locale(TymeslotWeb.Gettext) end)
      parent = self()

      spawn(fn -> send(parent, {:locale, fun.()}) end)

      assert_receive {:locale, "de"}
    end

    test "async/1, so text it builds is translated" do
      Gettext.put_locale(TymeslotWeb.Gettext, "de")

      message =
        Task.await(
          Tasks.async(fn -> Gettext.dgettext(TymeslotWeb.Gettext, "errors", "can't be blank") end)
        )

      assert message == "darf nicht leer sein"
    end
  end

  describe "the task names its caller as its cause" do
    test "with_context/1, run by a process the caller did not start" do
      test_pid = self()
      fun = Tasks.with_context(fn -> Process.get(:"$callers") end)

      spawn(fn -> send(test_pid, {:callers, fun.()}) end)

      assert_receive {:callers, [^test_pid]}
    end

    test "with_context/1 keeps the caller's own callers behind it" do
      test_pid = self()

      {fun, middle} =
        Task.await(
          Task.async(fn -> {Tasks.with_context(fn -> Process.get(:"$callers") end), self()} end)
        )

      spawn(fn -> send(test_pid, {:callers, fun.()}) end)

      assert_receive {:callers, [^middle, ^test_pid]}
    end
  end

  describe "run_within_heap/3" do
    @max_bytes 8_000_000

    defp within_heap(fun), do: Tasks.run_within_heap(Tymeslot.TaskSupervisor, @max_bytes, fun)

    test "answers what the function returns, run with its caller's context" do
      test_pid = self()

      assert {:ok, {context, callers}} =
               within_heap(fn -> {observed_context(), Process.get(:"$callers")} end)

      assert sorted(context) == sorted(@expected)
      assert callers == [test_pid]
    end

    test "stops a function that outgrows the limit, and only that" do
      assert within_heap(fn -> length(Enum.to_list(1..5_000_000)) end) == {:error, :out_of_memory}
      assert within_heap(fn -> length(Enum.to_list(1..50_000)) end) == {:ok, 50_000}
    end

    test "stops a function that takes too long" do
      test_pid = self()

      stuck = fn ->
        send(test_pid, {:stuck, self()})
        Process.sleep(:infinity)
      end

      assert Tasks.run_within_heap(Tymeslot.TaskSupervisor, @max_bytes, stuck, timeout: 50) ==
               {:error, :timeout}

      assert_received {:stuck, pid}
      refute Process.alive?(pid)
    end

    test "stops a function that takes too long when its caller has died" do
      test_pid = self()

      stuck = fn ->
        send(test_pid, {:stuck, self()})
        Process.sleep(:infinity)
      end

      caller =
        spawn(fn ->
          Tasks.run_within_heap(Tymeslot.TaskSupervisor, @max_bytes, stuck, timeout: 500)
        end)

      assert_receive {:stuck, pid}
      Process.exit(caller, :kill)
      ref = Process.monitor(pid)

      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
    end

    test "fails as the function does" do
      assert_raise ArgumentError, "feed boom", fn ->
        within_heap(fn -> raise ArgumentError, "feed boom" end)
      end

      assert catch_exit(within_heap(fn -> exit(:gone) end)) == :gone
      assert catch_throw(within_heap(fn -> throw(:ball) end)) == :ball
    end
  end

  describe "a crash inside a task" do
    setup do
      with_config(:error_tracker, enabled: true)

      :ok =
        :telemetry.attach(
          @telemetry_handler,
          [:error_tracker, :occurrence, :new],
          &__MODULE__.forward_occurrence/4,
          self()
        )

      :ok = CrashReporter.attach()

      on_exit(fn ->
        :telemetry.detach(@telemetry_handler)
        CrashReporter.detach()
      end)

      :ok
    end

    test "is recorded with the caller's correlation id and user" do
      CaptureLog.capture_log(fn ->
        {:ok, _pid} = Tasks.start_child(Tymeslot.TaskSupervisor, fn -> raise "task boom" end)

        assert_receive {:occurrence_recorded, occurrence}, 2_000

        assert occurrence.reason == "task boom"
        assert occurrence.context["correlation_id"] == "abc12345"
        assert occurrence.context["user_id"] == 7
      end)
    end
  end
end
