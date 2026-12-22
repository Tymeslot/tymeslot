defmodule Tymeslot.Workers.FallbackSyncSweepWorkerBatchingTest do
  @moduledoc """
  The fallback sweep reads integrations as a stream and decides and enqueues
  them one batch at a time, so it holds one batch in memory however many
  integrations there are, and spreads their jobs over the following minute.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :calendar

  import Tymeslot.Factory
  import Tymeslot.Test.ClockHelpers

  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.Workers.FallbackSyncSweepWorker
  alias Tymeslot.Workers.SyncGoogleCalendarWorker

  describe "perform/1 - batching" do
    test "enqueues every due integration past one batch, spread over the next minute" do
      # Consecutive ids, so no two of these 51 share a second. Named here, since
      # the sequence skips the ids other tests take meanwhile.
      integrations =
        for n <- 1..51 do
          insert(:calendar_integration,
            id: 900_000_000_000 + n,
            provider: "google",
            is_active: true
          )
        end

      # The sweep times its jobs from the clock it read when it started.
      started = ~U[2026-11-04 09:00:00.000000Z]
      freeze_clock(started)

      assert :ok = perform_job(FallbackSyncSweepWorker, %{})

      jobs = all_enqueued(worker: SyncGoogleCalendarWorker)

      assert jobs |> Enum.map(& &1.args["calendar_integration_id"]) |> Enum.sort() ==
               integrations |> Enum.map(& &1.id) |> Enum.sort()

      offsets = Enum.map(jobs, &DateTime.diff(&1.scheduled_at, started))
      assert Enum.reject(offsets, &(&1 in 0..59)) == []
      assert length(Enum.uniq(offsets)) == 51
    end

    test "gives an integration the same place in every sweep's minute" do
      integration = insert(:calendar_integration, provider: "google", is_active: true)

      offsets =
        for started <- [~U[2026-11-04 09:00:00.000000Z], ~U[2026-11-04 09:15:00.000000Z]] do
          freeze_clock(started)
          assert :ok = perform_job(FallbackSyncSweepWorker, %{})

          [job] = all_enqueued(worker: SyncGoogleCalendarWorker)
          Repo.delete!(job)
          assert job.args == %{"calendar_integration_id" => integration.id}
          DateTime.diff(job.scheduled_at, started)
        end

      assert [offset, offset] = offsets
    end
  end

  # An insert made inside a transaction holds Oban's unique lock until that
  # transaction commits: a Refresh or webhook enqueue for the same
  # integration meanwhile meets a conflict and is dropped. The sweep reads
  # each page by its own query and inserts outside any transaction.
  test "inserts every job outside a transaction, a full page's included" do
    for _n <- 1..51, do: insert(:calendar_integration, provider: "google", is_active: true)

    # Whether the inserting process is inside a transaction is a fact of that
    # process when the event fires, so the handler reads it there and
    # forwards the answer, for this test's own processes only.
    test_pid = self()

    TelemetryCapture.attach_handler([[:oban, :engine, :insert_job, :start]], fn _e, _m, _md ->
      send(test_pid, {:inserted, Repo.in_transaction?()})
    end)

    assert :ok = perform_job(FallbackSyncSweepWorker, %{})

    for _n <- 1..51, do: assert_received({:inserted, false})
    refute_received {:inserted, true}
  end
end
