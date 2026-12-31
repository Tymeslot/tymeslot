defmodule Tymeslot.Integrations.HealthCheckSchedulerTest do
  use Tymeslot.DataCase, async: false
  @moduletag :integrations
  @moduletag sync: [:mox_global, :app_env]

  use Oban.Testing, repo: Tymeslot.Repo
  import Tymeslot.Factory
  import Tymeslot.Integrations.HealthCheckTestSetup
  import Ecto.Query
  import ExUnit.CaptureLog
  import Mox

  alias Ecto.Changeset
  alias Oban.Job
  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Integrations.HealthCheck.ProviderHelpers
  alias Tymeslot.Integrations.HealthCheck.Scheduler
  alias Tymeslot.Repo
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Workers.IntegrationHealthWorker

  setup :verify_on_exit!
  setup :use_real_health_check

  describe "circuit breaker integration" do
    test "circuit breaker opens after repeated failures" do
      # Reset to ensure clean state
      CalendarCircuitBreaker.reset(:google)

      # Trip the circuit breaker by causing failures
      for _i <- 1..5 do
        CalendarCircuitBreaker.call(:google, fn -> {:provider_error, :api_failure} end)
      end

      # Verify circuit is open
      status = CalendarCircuitBreaker.status(:google)
      assert status.status == :open

      # Reset for other tests
      CalendarCircuitBreaker.reset(:google)
    end

    test "circuit breaker returns error when open" do
      # Trip the circuit
      for _i <- 1..5 do
        CalendarCircuitBreaker.call(:google, fn -> {:provider_error, :api_failure} end)
      end

      # Next call should return circuit_open
      result = CalendarCircuitBreaker.call(:google, fn -> {:ok, "should not execute"} end)
      assert {:error, :circuit_open} = result

      # Reset for other tests
      CalendarCircuitBreaker.reset(:google)
    end

    test "prevents duplicate job enqueueing when job already exists" do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user, is_active: true, provider: "google")

      # Manually insert a pending job
      %Job{}
      |> Changeset.change(%{
        worker: "Tymeslot.Workers.IntegrationHealthWorker",
        queue: "calendar_integrations",
        state: "available",
        args: %{
          "type" => "calendar",
          "integration_id" => integration.id
        },
        attempt: 0,
        max_attempts: 20,
        inserted_at: DateTime.utc_now(),
        scheduled_at: DateTime.utc_now()
      })
      |> Repo.insert!()

      initial_job_count =
        Repo.one(
          from j in Job,
            where: j.queue == "calendar_integrations",
            where: fragment("?->>'integration_id' = ?", j.args, ^to_string(integration.id)),
            select: count(j.id)
        )

      assert initial_job_count == 1

      # Try to enqueue again - should skip because job already exists
      Scheduler.schedule_all(force: true)

      final_job_count =
        Repo.one(
          from j in Job,
            where: j.queue == "calendar_integrations",
            where: fragment("?->>'integration_id' = ?", j.args, ^to_string(integration.id)),
            select: count(j.id)
        )

      # Should still be 1 (no duplicate created)
      assert final_job_count == 1
    end

    test "skips enqueue when circuit breaker is open" do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user, is_active: true, provider: "google")

      # Trip the circuit breaker
      for _i <- 1..5 do
        CalendarCircuitBreaker.call(:google, fn -> {:provider_error, :api_failure} end)
      end

      # Verify circuit is open
      status = CalendarCircuitBreaker.status(:google)
      assert status.status == :open

      # Now try to check integrations - should skip enqueueing due to open circuit
      Scheduler.schedule_all(force: true)

      # Verify no jobs were enqueued (circuit breaker prevented it)
      job_count =
        Repo.one(
          from j in Job,
            where: j.queue == "calendar_integrations",
            where: fragment("?->>'integration_id' = ?", j.args, ^to_string(integration.id)),
            select: count(j.id)
        )

      assert job_count == 0

      # Reset for other tests
      CalendarCircuitBreaker.reset(:google)
    end

    test "proceeds with enqueue when circuit breaker is closed" do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user, is_active: true, provider: "google")

      # Ensure circuit is closed
      CalendarCircuitBreaker.reset(:google)
      status = CalendarCircuitBreaker.status(:google)
      assert status.status == :closed

      # Check integrations - should enqueue normally
      Scheduler.schedule_all(force: true)

      # Verify job was enqueued
      job_count =
        Repo.one(
          from j in Job,
            where: j.queue == "calendar_integrations",
            where: fragment("?->>'integration_id' = ?", j.args, ^to_string(integration.id)),
            select: count(j.id)
        )

      assert job_count == 1
    end

    test "proceeds with enqueue when circuit breaker not found" do
      # Create a video integration with a provider that doesn't have a circuit breaker
      # Using "nonexistent_provider" which won't match any video circuit breaker
      user = insert(:user)

      integration =
        insert(:video_integration, user: user, is_active: true, provider: "nonexistent_provider")

      # Check integrations - should proceed with enqueue despite breaker not found
      Scheduler.schedule_all(force: true)

      # Verify job was still enqueued (despite circuit breaker not being found)
      # This ensures the system doesn't fail completely if circuit breaker has issues
      job_count =
        Repo.one(
          from j in Job,
            where: j.queue == "calendar_integrations",
            where: fragment("?->>'integration_id' = ?", j.args, ^to_string(integration.id)),
            select: count(j.id)
        )

      # Job should be enqueued despite circuit breaker issue (fail-safe behavior)
      assert job_count == 1
    end

    # Refusing an insert with something other than a changeset makes the sweep
    # raise on that one integration.
    test "an integration whose scheduling raises does not stop the sweep for the others" do
      integrations =
        for _n <- 1..3, do: insert(:calendar_integration, is_active: true, provider: "google")

      [first, second, third] = Enum.map(integrations, & &1.id)

      scheduled = fn ->
        for job <- all_enqueued(worker: IntegrationHealthWorker), do: job.args["integration_id"]
      end

      JobRefusal.refuse_inserts(&(Changeset.get_field(&1, :args)["integration_id"] == first))
      assert :ok = Scheduler.schedule_all(force: true)
      assert Enum.sort(scheduled.()) == [second, third]

      # Whichever one the sweep comes to last, one that raises comes before it.
      Repo.delete_all(Job)
      JobRefusal.refuse_inserts(&(Changeset.get_field(&1, :args)["integration_id"] == third))
      assert :ok = Scheduler.schedule_all(force: true)
      assert Enum.sort(scheduled.()) == [first, second]
    end

    test "custom video integration enqueues without unknown circuit breaker warning" do
      user = insert(:user)

      integration =
        insert(:video_integration,
          user: user,
          is_active: true,
          provider: "custom",
          custom_meeting_url: "https://example.com"
        )

      log =
        capture_log(fn ->
          Scheduler.schedule_all(force: true)
        end)

      # :custom has no circuit breaker — scheduler should proceed silently
      refute log =~ "Unknown circuit breaker status"

      job_count =
        Repo.one(
          from j in Job,
            where: j.queue == "calendar_integrations",
            where: fragment("?->>'integration_id' = ?", j.args, ^to_string(integration.id)),
            select: count(j.id)
        )

      assert job_count == 1
    end

    test "safe_to_existing_atom handles unrecognized provider names" do
      # An unknown name would raise ArgumentError from String.to_existing_atom;
      # the rescue clause turns it into nil and logs instead.
      log =
        capture_log(fn ->
          assert ProviderHelpers.safe_to_existing_atom("goggle_invalid_provider") == nil
        end)

      assert log =~ "Provider name not recognised"

      assert ProviderHelpers.safe_to_existing_atom("google") == :google
      assert ProviderHelpers.safe_to_existing_atom("outlook") == :outlook
      assert ProviderHelpers.safe_to_existing_atom("mirotalk") == :mirotalk
      assert ProviderHelpers.safe_to_existing_atom(nil) == nil
    end
  end
end
