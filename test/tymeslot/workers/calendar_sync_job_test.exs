defmodule Tymeslot.Workers.CalendarSyncJobTest do
  @moduledoc """
  The job boundary every calendar sync worker shares: which integration a
  cycle runs for, what a gone or undecryptable one ends as, and that a wait
  the bound cuts short reaches the health streak as the failure it is.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :workers
  @moduletag :calendar

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.HealthCheck.Monitor
  alias Tymeslot.Integrations.Shared.ReauthHandling
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.Workers.CalendarSyncJob

  setup do
    with_scoped_config(:tymeslot, :sync_failure_unhealthy_threshold, 3)
    :ok
  end

  defp job(integration_id, meta \\ %{}) do
    %Oban.Job{
      args: %{"calendar_integration_id" => integration_id},
      attempt: 1,
      meta: meta,
      worker: "Tymeslot.Workers.SyncCalDavCalendarWorker"
    }
  end

  defp failures(integration),
    do:
      Monitor.get_state(:calendar, integration.id, integration.user_id).consecutive_sync_failures

  defp waiting_cycle, do: fn _integration -> {:snooze, 120} end

  @bound [max_snoozes: 12, exhausted_reason: "Server did not recover"]

  test "runs the cycle with the integration the job names" do
    integration = insert(:calendar_integration, provider: "caldav")
    test_pid = self()

    assert :ok =
             CalendarSyncJob.run(job(integration.id), fn loaded ->
               send(test_pid, {:ran_for, loaded.id})
               :ok
             end)

    assert_received {:ran_for, id}
    assert id == integration.id
  end

  test "discards a job whose integration is gone, without running the cycle" do
    assert {:discard, "Integration not found"} =
             CalendarSyncJob.run(job(-1), fn _integration -> flunk("cycle ran") end)
  end

  test "flags an integration whose credentials no longer decrypt, without running the cycle" do
    integration =
      insert(:calendar_integration,
        provider: "caldav",
        needs_reauth: false,
        username_encrypted: :crypto.strong_rand_bytes(40),
        password_encrypted: :crypto.strong_rand_bytes(40)
      )

    assert {:discard, reason} =
             CalendarSyncJob.run(job(integration.id), fn _integration -> flunk("cycle ran") end)

    assert reason == ReauthHandling.discard_reason()

    assert {:error, :requires_reencryption, %{needs_reauth: true}} =
             CalendarIntegrationQueries.get(integration.id)
  end

  test "discards another provider's integration without touching its health" do
    integration = insert(:calendar_integration, provider: "google")

    assert {:discard, "Integration is not outlook"} =
             CalendarSyncJob.run(job(integration.id), fn _integration -> flunk("cycle ran") end,
               provider: "outlook"
             )

    assert failures(integration) == 0
  end

  # A cache write that finds its integration deleted answers
  # `{:error, :integration_gone}`; a provider that folds the reason into its
  # own failure shape (Outlook's transient/hard class) still fails once the
  # row is gone. Either way the job ends as one whose integration was gone at
  # the start does, and nothing is recorded against its health.
  describe "an integration deleted while its cycle runs" do
    setup do
      %{integration: insert(:calendar_integration, provider: "caldav")}
    end

    for {label, failure} <- [
          {"a cache write refused as gone", {:error, :integration_gone}},
          {"a failure of the provider's own shape", {:error, {:delta_sync_failed, :transient}}}
        ] do
      test "#{label} is discarded as not found", %{integration: integration} do
        assert {:discard, "Integration not found"} =
                 CalendarSyncJob.run(job(integration.id), fn loaded ->
                   Repo.delete!(loaded)
                   unquote(Macro.escape(failure))
                 end)

        assert failures(integration) == 0
      end
    end

    test "a failure while the integration still exists is recorded as one", %{
      integration: integration
    } do
      assert {:error, :timeout} =
               CalendarSyncJob.run(job(integration.id), fn _loaded -> {:error, :timeout} end)

      assert failures(integration) == 1
    end
  end

  describe "a cycle waiting out an unavailable provider" do
    setup do
      %{integration: insert(:calendar_integration, provider: "caldav")}
    end

    test "snoozes under the bound and leaves health alone", %{integration: integration} do
      assert {:snooze, 120} =
               CalendarSyncJob.run(
                 job(integration.id, %{"snoozed" => 10}),
                 waiting_cycle(),
                 @bound
               )

      assert failures(integration) == 0
    end

    test "fails at the bound, and the failure counts towards the streak",
         %{integration: integration} do
      assert {:error, "Server did not recover"} =
               CalendarSyncJob.run(
                 job(integration.id, %{"snoozed" => 11}),
                 waiting_cycle(),
                 @bound
               )

      assert failures(integration) == 1
    end

    test "is not bounded when the worker names no budget", %{integration: integration} do
      assert {:snooze, 120} =
               CalendarSyncJob.run(job(integration.id, %{"snoozed" => 500}), waiting_cycle())
    end
  end

  test "a failed cycle counts towards the streak and a completed one clears it" do
    integration = insert(:calendar_integration, provider: "caldav")

    assert {:error, :boom} =
             CalendarSyncJob.run(job(integration.id), fn _integration -> {:error, :boom} end)

    assert failures(integration) == 1

    assert :ok = CalendarSyncJob.run(job(integration.id), fn _integration -> :ok end)
    assert failures(integration) == 0
  end

  describe "the sync span" do
    setup do
      %{ref: TelemetryCapture.attach([[:tymeslot, :calendar, :sync, :stop]])}
    end

    for {label, result, outcome} <- [
          {"a clean cycle", :ok, :ok},
          {"a cycle that finished with a notice", {:completed, "Partly synced"},
           :completed_with_notice},
          {"a cycle that waits", {:snooze, 120}, :snoozed},
          {"a failed cycle", {:error, :boom}, :error},
          {"a cycle the provider turned away", {:discard, "No calendars"}, :discarded}
        ] do
      test "#{label} ends as #{outcome}", %{ref: ref} do
        integration = insert(:calendar_integration, provider: "caldav")

        CalendarSyncJob.run(job(integration.id), fn _integration ->
          unquote(Macro.escape(result))
        end)

        assert_received {[:tymeslot, :calendar, :sync, :stop], ^ref, %{duration: duration},
                         %{provider: :caldav, outcome: unquote(outcome)} = metadata}

        assert is_integer(duration)

        assert metadata |> Map.keys() |> Enum.sort() == [
                 :outcome,
                 :provider,
                 :telemetry_span_context
               ]

        refute_received {[:tymeslot, :calendar, :sync, :stop], ^ref, _, _}
      end
    end

    test "a verdict outside the known set ends as other", %{ref: ref} do
      integration = insert(:calendar_integration, provider: "caldav")

      assert {:cancel, "Stopped"} =
               CalendarSyncJob.run(job(integration.id), fn _integration ->
                 {:cancel, "Stopped"}
               end)

      assert_received {[:tymeslot, :calendar, :sync, :stop], ^ref, _,
                       %{provider: :caldav, outcome: :other}}
    end

    test "an integration that is gone has no provider to name", %{ref: ref} do
      CalendarSyncJob.run(job(-1), fn _integration -> flunk("cycle ran") end)

      assert_received {[:tymeslot, :calendar, :sync, :stop], ^ref, _,
                       %{provider: :none, outcome: :integration_gone}}
    end

    test "credentials that no longer decrypt are their own outcome", %{ref: ref} do
      integration =
        insert(:calendar_integration,
          provider: "caldav",
          needs_reauth: false,
          username_encrypted: :crypto.strong_rand_bytes(40),
          password_encrypted: :crypto.strong_rand_bytes(40)
        )

      CalendarSyncJob.run(job(integration.id), fn _integration -> flunk("cycle ran") end)

      assert_received {[:tymeslot, :calendar, :sync, :stop], ^ref, _,
                       %{provider: :caldav, outcome: :needs_reencryption}}
    end

    test "another provider's integration is a mismatch", %{ref: ref} do
      integration = insert(:calendar_integration, provider: "google")

      CalendarSyncJob.run(job(integration.id), fn _integration -> flunk("cycle ran") end,
        provider: "outlook"
      )

      assert_received {[:tymeslot, :calendar, :sync, :stop], ^ref, _,
                       %{provider: :google, outcome: :provider_mismatch}}
    end

    test "a job of another account is discarded as such", %{ref: ref} do
      integration = insert(:calendar_integration, provider: "outlook")
      job = job(integration.id)
      job = %{job | args: Map.put(job.args, "account_id", nil)}

      assert {:discard, "Integration connected to another account"} =
               CalendarSyncJob.run(job, fn _integration -> flunk("cycle ran") end)

      assert_received {[:tymeslot, :calendar, :sync, :stop], ^ref, _,
                       %{provider: :outlook, outcome: :account_changed}}
    end

    test "an integration deleted mid-cycle ends as gone", %{ref: ref} do
      integration = insert(:calendar_integration, provider: "caldav")

      CalendarSyncJob.run(job(integration.id), fn loaded ->
        Repo.delete!(loaded)
        {:error, :integration_gone}
      end)

      assert_received {[:tymeslot, :calendar, :sync, :stop], ^ref, _,
                       %{provider: :caldav, outcome: :integration_gone}}
    end
  end

  describe "a cycle that raises" do
    setup do
      %{ref: TelemetryCapture.attach([[:tymeslot, :calendar, :sync, :exception]])}
    end

    test "re-raises and emits the exception event with the kind of failure", %{ref: ref} do
      integration = insert(:calendar_integration, provider: "caldav")

      assert_raise RuntimeError, "cycle blew up", fn ->
        CalendarSyncJob.run(job(integration.id), fn _integration -> raise "cycle blew up" end)
      end

      assert_received {[:tymeslot, :calendar, :sync, :exception], ^ref, %{duration: duration},
                       %{kind: :error}}

      assert is_integer(duration)
      refute_received {[:tymeslot, :calendar, :sync, :exception], ^ref, _, _}
    end

    test "a thrown value is reported under its own kind", %{ref: ref} do
      integration = insert(:calendar_integration, provider: "caldav")

      assert catch_throw(
               CalendarSyncJob.run(job(integration.id), fn _integration -> throw(:abort) end)
             ) == :abort

      assert_received {[:tymeslot, :calendar, :sync, :exception], ^ref, _, %{kind: :throw}}
    end
  end

  describe "telling the organiser's open calendars" do
    setup do
      integration = insert(:calendar_integration, provider: "caldav")
      Phoenix.PubSub.subscribe(Tymeslot.PubSub, "calendar_events:#{integration.user_id}")
      %{integration: integration}
    end

    test "a failed cycle is broadcast", %{integration: integration} do
      CalendarSyncJob.run(job(integration.id), fn _integration -> {:error, :unreachable} end)

      user_id = integration.user_id
      integration_id = integration.id
      assert_receive {:calendar_sync_failed, ^user_id, ^integration_id}
    end

    test "a discarded cycle is broadcast", %{integration: integration} do
      CalendarSyncJob.run(job(integration.id), fn _integration -> {:discard, "No calendars"} end)

      integration_id = integration.id
      assert_receive {:calendar_sync_failed, _user_id, ^integration_id}
    end

    test "a cycle that succeeds or waits is not", %{integration: integration} do
      CalendarSyncJob.run(job(integration.id), fn _integration -> :ok end)
      CalendarSyncJob.run(job(integration.id), fn _integration -> {:snooze, 60} end, @bound)

      refute_received {:calendar_sync_failed, _user_id, _integration_id}
    end
  end
end
