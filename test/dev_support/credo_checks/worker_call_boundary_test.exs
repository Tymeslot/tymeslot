Code.require_file(
  "dev_support/credo_checks/worker_call_boundary.ex",
  Path.join(__DIR__, "../../..")
)

defmodule CredoChecks.WorkerCallBoundaryTest do
  use Credo.Test.Case, async: true

  alias CredoChecks.WorkerCallBoundary

  @moduletag :dev_support

  @domain_file "lib/tymeslot/bookings/some_module.ex"

  setup_all do
    Application.ensure_all_started(:credo)
    :ok
  end

  defp check(source, filename \\ @domain_file, params \\ []) do
    source
    |> to_source_file(filename)
    |> run_check(WorkerCallBoundary, params)
  end

  describe "calls on a worker outside the workers" do
    test "a call through an alias is flagged at the call, naming the worker" do
      """
      defmodule Tymeslot.Bookings.SomeModule do
        alias Tymeslot.Workers.VideoSyncWorker

        def go(meeting), do: VideoSyncWorker.release(meeting)
      end
      """
      |> check()
      |> assert_issue(fn issue ->
        assert issue.line_no == 4
        assert issue.trigger == "VideoSyncWorker.release"
        assert issue.message =~ "`Tymeslot.Workers.VideoSyncWorker.release`"
      end)
    end

    test "a call through a multi-alias entry or an as: alias is flagged" do
      """
      defmodule Tymeslot.Bookings.SomeModule do
        alias Tymeslot.Workers.{Other, VideoSyncWorker}
        alias Tymeslot.Workers.CalendarEventWorker, as: Calendar

        def go(meeting), do: VideoSyncWorker.release(meeting)
        def wait, do: Calendar.attempt_timeout_ms()
      end
      """
      |> check()
      |> assert_issues(fn issues ->
        assert issues |> Enum.map(& &1.trigger) |> Enum.sort() ==
                 ["Calendar.attempt_timeout_ms", "VideoSyncWorker.release"]
      end)
    end

    test "a call naming the worker in full is flagged" do
      """
      defmodule Tymeslot.Bookings.SomeModule do
        def go(id), do: Tymeslot.Workers.AccountFilesPurgeWorker.purge(id)
      end
      """
      |> check()
      |> assert_issue(fn issue ->
        assert issue.trigger == "Tymeslot.Workers.AccountFilesPurgeWorker.purge"
      end)
    end

    test "a module directly in a Workers namespace is a worker whatever its name" do
      """
      defmodule Tymeslot.Meetings.SomeModule do
        alias Tymeslot.MeetingPayments.Workers.ReconcileAwaitingPayments

        def go(payment), do: ReconcileAwaitingPayments.reconcile(payment)
      end
      """
      |> check()
      |> assert_issue(fn issue ->
        assert issue.message =~
                 "`Tymeslot.MeetingPayments.Workers.ReconcileAwaitingPayments.reconcile`"
      end)
    end

    test "a capture is flagged" do
      """
      defmodule Tymeslot.Bookings.SomeModule do
        alias Tymeslot.Workers.VideoSyncWorker

        def go(meetings), do: Enum.map(meetings, &VideoSyncWorker.release/1)
      end
      """
      |> check()
      |> assert_issue(fn issue -> assert issue.trigger == "VideoSyncWorker.release" end)
    end
  end

  describe "what may be asked of a worker" do
    test "building, queueing and rescheduling its job are not flagged" do
      """
      defmodule Tymeslot.Bookings.SomeModule do
        alias Tymeslot.Workers.VideoSyncWorker
        alias TymeslotSaas.Payments.WithdrawalWorker

        def go(meeting, id) do
          VideoSyncWorker.new(%{})
          WithdrawalWorker.new_for_withdrawal(id)
          VideoSyncWorker.enqueue(meeting.id, "update")
          VideoSyncWorker.enqueue_release(meeting)
          VideoSyncWorker.schedule_cleanup(meeting)
          VideoSyncWorker.reschedule(meeting)
        end
      end
      """
      |> check()
      |> refute_issues()
    end

    test "a helper in a Workers namespace, nested or listed, is not a worker" do
      """
      defmodule Tymeslot.Bookings.SomeModule do
        alias Tymeslot.Workers.Backoff
        alias Tymeslot.Workers.VideoRoom.ErrorPolicy

        def go(attempt, reason) do
          Backoff.ladder(attempt, [30])
          ErrorPolicy.categorize(reason)
        end
      end
      """
      |> check()
      |> refute_issues()
    end

    test "the :helpers param replaces the default list" do
      """
      defmodule Tymeslot.Bookings.SomeModule do
        alias Tymeslot.Workers.Backoff

        def go(attempt), do: Backoff.ladder(attempt, [30])
      end
      """
      |> check(@domain_file, helpers: [])
      |> assert_issue()
    end

    test "Oban's own modules and typespecs are not flagged" do
      """
      defmodule Tymeslot.Jobs.SomeQueries do
        alias Tymeslot.Workers.VideoSyncWorker

        @spec go(VideoSyncWorker.t()) :: module()
        def go(_job), do: Oban.Worker.from_string("Tymeslot.Workers.VideoSyncWorker")
      end
      """
      |> check()
      |> refute_issues()
    end
  end

  describe "files out of scope" do
    @call """
    defmodule Tymeslot.Workers.SomeHelper do
      alias Tymeslot.Workers.VideoSyncWorker

      def go(meeting), do: VideoSyncWorker.release(meeting)
    end
    """

    test "a module under a Workers namespace may call a worker" do
      @call |> check("lib/tymeslot/workers/some_helper.ex") |> refute_issues()
    end

    test "a module that uses Oban.Worker may call a worker" do
      """
      defmodule Tymeslot.Integrations.Calendar.TokenRefreshJob do
        use Oban.Worker, queue: :default

        alias Tymeslot.Workers.VideoSyncWorker

        def go(meeting), do: VideoSyncWorker.release(meeting)
      end
      """
      |> check("lib/tymeslot/integrations/calendar/token_refresh_job.ex")
      |> refute_issues()
    end

    test "mix tasks, tests, files outside lib and allowed files are skipped" do
      source =
        String.replace(@call, "Tymeslot.Workers.SomeHelper", "Tymeslot.Bookings.SomeModule")

      assert check(source) != []

      for filename <- [
            "lib/mix/tasks/some_task.ex",
            "test/tymeslot/some_test.exs",
            "dev_support/some_tool.ex"
          ] do
        assert check(source, filename) == [], filename
      end

      assert check(source, @domain_file, allowed: ["bookings/some_module.ex"]) == []
    end
  end
end
