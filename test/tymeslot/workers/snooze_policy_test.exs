defmodule Tymeslot.Workers.SnoozePolicyTest do
  use Tymeslot.DataCase, async: true

  @moduletag :workers

  import Tymeslot.WorkerTestHelpers, only: [persisted_job: 3]

  alias Ecto.UUID
  alias Oban.Job
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.SnoozePolicy

  describe "executions/1" do
    test "counts a job that has never snoozed by its attempt alone" do
      assert SnoozePolicy.executions(%Job{attempt: 3, meta: %{}}) == 3
    end

    test "counts the same executions however Oban splits them across the 2.24 boundary" do
      # The same nine runs of one job, five of them genuine attempts and four
      # of them snoozes, as each Oban version records it. Up to 2.23 a snooze
      # stayed in `attempt`; from 2.24 it is rolled out of `attempt` and into
      # `meta["snoozed"]`. A bound measured on this number is unmoved by the
      # bump; one measured on `attempt` silently loses four of the nine.
      assert SnoozePolicy.executions(%Job{attempt: 9, meta: %{}}) == 9
      assert SnoozePolicy.executions(%Job{attempt: 5, meta: %{"snoozed" => 4}}) == 9
    end

    test "ignores a snooze count that is not a usable number" do
      # `meta` is a JSONB map any caller may write, and a job that cannot be
      # counted must still run rather than die on an ArithmeticError.
      assert SnoozePolicy.executions(%Job{attempt: 2, meta: %{"snoozed" => "lots"}}) == 2
    end

    test "leaves out the waits for the operator, which have a bound of their own" do
      meta = %{"snoozed" => 9, "operator_waits" => 7}
      assert SnoozePolicy.executions(%Job{attempt: 2, meta: meta}) == 4
    end

    test "leaves out the waits for a reconnection, which have a bound of their own" do
      meta = %{"snoozed" => 9, "operator_waits" => 2, "reconnect_waits" => 5}
      assert SnoozePolicy.executions(%Job{attempt: 2, meta: meta}) == 4
    end

    test "still counts a run whose predecessor died after recording its wait" do
      assert SnoozePolicy.executions(%Job{attempt: 1, meta: %{"operator_waits" => 1}}) == 1
    end
  end

  describe "snooze_or_exhaust/2" do
    test "snoozes for base_seconds while under the execution budget" do
      assert {:snooze, 120} =
               SnoozePolicy.snooze_or_exhaust(1, max_snoozes: 10, base_seconds: 120)
    end

    test "adds jitter within the given bound" do
      assert {:snooze, seconds} =
               SnoozePolicy.snooze_or_exhaust(1,
                 max_snoozes: 10,
                 base_seconds: 120,
                 jitter_seconds: 30
               )

      assert seconds > 120
      assert seconds <= 150
    end

    test "returns :exhausted once the execution budget is spent" do
      assert :exhausted = SnoozePolicy.snooze_or_exhaust(10, max_snoozes: 10, base_seconds: 120)
      assert :exhausted = SnoozePolicy.snooze_or_exhaust(11, max_snoozes: 10, base_seconds: 120)
    end

    test "still snoozes on the execution right before the budget" do
      assert {:snooze, _seconds} =
               SnoozePolicy.snooze_or_exhaust(9, max_snoozes: 10, base_seconds: 120)
    end
  end

  describe "wait_for_operator/2" do
    test "waits longer each time, for over a day in all, then gives up" do
      waits =
        for waited <- 0..10 do
          assert {:snooze, seconds} =
                   SnoozePolicy.wait_for_operator(stored_job(%{"operator_waits" => waited}))

          seconds
        end

      assert hd(waits) in 300..360
      assert List.last(waits) in 21_600..21_660
      assert Enum.sum(waits) > 24 * 60 * 60

      spent = stored_job(%{"operator_waits" => 11})
      assert SnoozePolicy.wait_for_operator(spent) == :exhausted
    end

    test "records each wait on the job, so that the next one is longer" do
      job = stored_job(%{"snoozed" => 9})

      assert {:snooze, first} = SnoozePolicy.wait_for_operator(job)
      assert first in 300..360

      stored = Repo.reload!(job)
      assert stored.meta["operator_waits"] == 1

      assert {:snooze, second} = SnoozePolicy.wait_for_operator(stored)
      assert second in 600..660
    end

    test "does not wait when the wait cannot be recorded, as it could not be bounded" do
      deleted = %Job{id: 9_000_000_000, attempt: 1, meta: %{}}
      assert SnoozePolicy.wait_for_operator(deleted) == :exhausted
    end

    test "neither waits nor records a wait there is no time for" do
      job = stored_job(%{"operator_waits" => 1})

      assert SnoozePolicy.wait_for_operator(job, &(&1 < 600)) == :exhausted
      assert Repo.reload!(job).meta["operator_waits"] == 1

      assert {:snooze, _seconds} = SnoozePolicy.wait_for_operator(job, &(&1 < 700))
    end
  end

  describe "wait_for_reconnect/1" do
    test "waits a day at a time for two weeks, recording each wait, then gives up" do
      job = stored_job(%{"snoozed" => 9, "operator_waits" => 9})

      last =
        Enum.reduce(1..14, job, fn wait, job ->
          assert {:snooze, 86_400} = SnoozePolicy.wait_for_reconnect(job)
          stored = Repo.reload!(job)
          assert stored.meta["reconnect_waits"] == wait
          stored
        end)

      assert SnoozePolicy.wait_for_reconnect(last) == :exhausted
      assert last.meta["operator_waits"] == 9
    end

    test "does not wait when the wait cannot be recorded, as it could not be bounded" do
      deleted = %Job{id: 9_000_000_000, attempt: 1, meta: %{}}
      assert SnoozePolicy.wait_for_reconnect(deleted) == :exhausted
    end
  end

  describe "wait_in_line/2" do
    test "counts its waits apart from every other snooze" do
      job = stored_job(%{"snoozed" => 9})
      opts = [max_snoozes: 3, base_seconds: 10]

      assert {:snooze, 10} = SnoozePolicy.wait_in_line(job, opts)
      assert {:snooze, 10} = job |> Repo.reload!() |> SnoozePolicy.wait_in_line(opts)

      last = Repo.reload!(job)
      assert last.meta["in_line_waits"] == 2
      assert SnoozePolicy.wait_in_line(last, opts) == :exhausted

      assert SnoozePolicy.executions(%Job{
               attempt: 1,
               meta: %{"snoozed" => 9, "in_line_waits" => 2}
             }) ==
               8
    end
  end

  describe "bound/3" do
    @opts [max_snoozes: 12, reason: "gave up"]

    test "passes a snooze through while executions are under the bound" do
      assert {:snooze, 120} =
               SnoozePolicy.bound(
                 {:snooze, 120},
                 %Job{attempt: 1, meta: %{"snoozed" => 10}},
                 @opts
               )
    end

    test "turns a snooze into an error once executions reach the bound" do
      assert {:error, "gave up"} =
               SnoozePolicy.bound(
                 {:snooze, 120},
                 %Job{attempt: 1, meta: %{"snoozed" => 11}},
                 @opts
               )
    end

    test "leaves any other result alone, however many executions" do
      job = %Job{attempt: 1, meta: %{"snoozed" => 50}}

      assert :ok = SnoozePolicy.bound(:ok, job, @opts)
      assert {:error, :boom} = SnoozePolicy.bound({:error, :boom}, job, @opts)
      assert {:discard, "x"} = SnoozePolicy.bound({:discard, "x"}, job, @opts)
    end
  end

  defp stored_job(meta) do
    args = %{"action" => "create", "meeting_id" => UUID.generate()}
    persisted_job(CalendarEventWorker, args, meta: meta)
  end
end
