defmodule Tymeslot.Workers.IntegrationAutoPauseWorkerTest do
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :integrations
  @moduletag :workers

  import Tymeslot.TestFixtures
  import Tymeslot.WorkerTestHelpers, only: [insert_unhealthy_health_row: 4]

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationActivationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Video.VideoIntegrationQueries
  alias Tymeslot.Profiles.ProfileQueries
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.IntegrationAutoPauseWorker

  setup do
    user = create_user_fixture()
    %{user: user}
  end

  # The number of days each enqueued "paused" email will state.
  defp paused_email_days do
    for %{args: %{"action" => "send_integration_paused_notification"} = args} <-
          all_enqueued(worker: EmailWorker),
        do: args["cutoff_days"]
  end

  describe "perform/1 — prolonged unhealthy trigger" do
    test "marks calendar integrations unhealthy for 14+ days and schedules email", %{
      user: user
    } do
      integration = insert(:calendar_integration, user: user, is_active: true)

      old_unhealthy = DateTime.add(DateTime.utc_now(), -15 * 24 * 3600, :second)

      insert_unhealthy_health_row(user, :calendar, integration.id,
        became_unhealthy_at: old_unhealthy,
        consecutive_hard_failures: 5
      )

      assert :ok = IntegrationAutoPauseWorker.perform(%Oban.Job{})

      {:ok, paused} = CalendarIntegrationQueries.get(integration.id)
      assert %{is_active: true, paused_by_system_at: %DateTime{}} = paused

      assert_enqueued(
        worker: EmailWorker,
        args: %{
          "action" => "send_integration_paused_notification",
          "user_id" => user.id,
          "integration_id" => integration.id,
          "integration_type" => "calendar"
        }
      )
    end

    test "deactivates video integrations unhealthy for 14+ days", %{user: user} do
      integration = insert(:video_integration, user: user, is_active: true)

      old_unhealthy = DateTime.add(DateTime.utc_now(), -15 * 24 * 3600, :second)

      insert_unhealthy_health_row(user, :video, integration.id,
        became_unhealthy_at: old_unhealthy,
        consecutive_hard_failures: 5
      )

      assert :ok = IntegrationAutoPauseWorker.perform(%Oban.Job{})

      {:ok, paused} = VideoIntegrationQueries.get(integration.id)
      assert paused.is_active == false
    end

    test "leaves integrations unhealthy for less than 14 days alone", %{user: user} do
      integration = insert(:calendar_integration, user: user, is_active: true)

      recent = DateTime.add(DateTime.utc_now(), -10 * 24 * 3600, :second)

      insert_unhealthy_health_row(user, :calendar, integration.id,
        became_unhealthy_at: recent,
        consecutive_hard_failures: 5
      )

      assert :ok = IntegrationAutoPauseWorker.perform(%Oban.Job{})

      {:ok, still_active} = CalendarIntegrationQueries.get(integration.id)
      assert still_active.is_active == true

      refute_enqueued(
        worker: EmailWorker,
        args: %{"action" => "send_integration_paused_notification"}
      )
    end
  end

  describe "perform/1 — telemetry" do
    setup do
      %{ref: TelemetryCapture.attach([[:tymeslot, :integration, :auto_paused]])}
    end

    test "names the sustained hard failures that paused a calendar", %{user: user, ref: ref} do
      integration = insert(:calendar_integration, user: user, provider: "caldav")

      insert_unhealthy_health_row(user, :calendar, integration.id,
        became_unhealthy_at: DateTime.add(DateTime.utc_now(), -3 * 24 * 3600, :second),
        consecutive_hard_failures: 200
      )

      assert :ok = IntegrationAutoPauseWorker.perform(%Oban.Job{})

      assert_received {[:tymeslot, :integration, :auto_paused], ^ref, %{count: 1},
                       %{kind: :calendar, provider: :caldav, trigger: :sustained_hard_failures}}
    end

    test "names the prolonged unhealthy streak that paused a calendar", %{user: user, ref: ref} do
      integration = insert(:calendar_integration, user: user, provider: "caldav")

      insert_unhealthy_health_row(user, :calendar, integration.id,
        became_unhealthy_at: DateTime.add(DateTime.utc_now(), -15 * 24 * 3600, :second),
        consecutive_hard_failures: 5
      )

      assert :ok = IntegrationAutoPauseWorker.perform(%Oban.Job{})

      assert_received {[:tymeslot, :integration, :auto_paused], ^ref, %{count: 1},
                       %{kind: :calendar, provider: :caldav, trigger: :prolonged_unhealthy}}
    end

    test "names both when both thresholds were crossed", %{user: user, ref: ref} do
      integration = insert(:calendar_integration, user: user, provider: "caldav")

      insert_unhealthy_health_row(user, :calendar, integration.id,
        became_unhealthy_at: DateTime.add(DateTime.utc_now(), -15 * 24 * 3600, :second),
        consecutive_hard_failures: 200
      )

      assert :ok = IntegrationAutoPauseWorker.perform(%Oban.Job{})

      assert_received {[:tymeslot, :integration, :auto_paused], ^ref, %{count: 1},
                       %{kind: :calendar, provider: :caldav, trigger: :both}}
    end

    test "reports a video integration under its own kind", %{user: user, ref: ref} do
      integration = insert(:video_integration, user: user, provider: "zoom")

      insert_unhealthy_health_row(user, :video, integration.id,
        became_unhealthy_at: DateTime.add(DateTime.utc_now(), -3600, :second),
        consecutive_hard_failures: 200
      )

      assert :ok = IntegrationAutoPauseWorker.perform(%Oban.Job{})

      assert_received {[:tymeslot, :integration, :auto_paused], ^ref, %{count: 1},
                       %{kind: :video, provider: :zoom, trigger: :sustained_hard_failures}}
    end

    test "reports nothing for an integration that is still within both thresholds",
         %{user: user, ref: ref} do
      integration = insert(:calendar_integration, user: user, provider: "caldav")

      insert_unhealthy_health_row(user, :calendar, integration.id,
        became_unhealthy_at: DateTime.add(DateTime.utc_now(), -3 * 24 * 3600, :second),
        consecutive_hard_failures: 5
      )

      assert :ok = IntegrationAutoPauseWorker.perform(%Oban.Job{})

      assert {:ok, %{is_active: true}} = CalendarIntegrationQueries.get(integration.id)
      refute_received {[:tymeslot, :integration, :auto_paused], ^ref, _, _}
    end
  end

  describe "perform/1 — sustained hard-failures trigger" do
    test "deactivates integrations with 168+ consecutive hard failures even when streak is short",
         %{user: user} do
      integration = insert(:calendar_integration, user: user, is_active: true)

      # Only 3 days unhealthy — well below the 14-day calendar cutoff. The
      # hard-failure count alone should still trigger the pause.
      recent = DateTime.add(DateTime.utc_now(), -3 * 24 * 3600, :second)

      insert_unhealthy_health_row(user, :calendar, integration.id,
        became_unhealthy_at: recent,
        consecutive_hard_failures: 200
      )

      assert :ok = IntegrationAutoPauseWorker.perform(%Oban.Job{})

      {:ok, paused} = CalendarIntegrationQueries.get(integration.id)
      assert %{is_active: true, paused_by_system_at: %DateTime{}} = paused

      # The email states the days it had been failing, not the 14-day cutoff.
      assert paused_email_days() == [3]
    end

    test "the email says one day when the integration has been unhealthy for less",
         %{user: user} do
      integration = insert(:video_integration, user: user, is_active: true)

      insert_unhealthy_health_row(user, :video, integration.id,
        became_unhealthy_at: DateTime.add(DateTime.utc_now(), -3600, :second),
        consecutive_hard_failures: 200
      )

      assert :ok = IntegrationAutoPauseWorker.perform(%Oban.Job{})

      assert paused_email_days() == [1]
    end

    test "pauses and emails when the start of the unhealthy streak is not recorded",
         %{user: user} do
      integration = insert(:calendar_integration, user: user, is_active: true)

      user
      |> insert_unhealthy_health_row(:calendar, integration.id, consecutive_hard_failures: 200)
      |> Changeset.change(became_unhealthy_at: nil)
      |> Repo.update!()

      assert :ok = IntegrationAutoPauseWorker.perform(%Oban.Job{})

      assert {:ok, %{paused_by_system_at: %DateTime{}}} =
               CalendarIntegrationQueries.get(integration.id)

      assert paused_email_days() == [1]
    end

    test "leaves flappy integrations alone (low consecutive hard failures, recent streak)",
         %{user: user} do
      integration = insert(:calendar_integration, user: user, is_active: true)

      recent = DateTime.add(DateTime.utc_now(), -5 * 24 * 3600, :second)

      insert_unhealthy_health_row(user, :calendar, integration.id,
        became_unhealthy_at: recent,
        consecutive_hard_failures: 10
      )

      assert :ok = IntegrationAutoPauseWorker.perform(%Oban.Job{})

      {:ok, still_active} = CalendarIntegrationQueries.get(integration.id)
      assert still_active.is_active == true
    end
  end

  # The paused calendar takes no bookings, so it cannot stay the primary
  # while the user has another one that can.
  describe "perform/1 — pausing the primary calendar" do
    test "hands the primary to the user's other bookable calendar", %{user: user} do
      primary = insert(:calendar_integration, user: user, is_active: true)
      other = insert(:calendar_integration, user: user, is_active: true)
      {:ok, _profile} = ProfileQueries.set_primary_calendar_integration(user.id, primary.id)

      insert_unhealthy_health_row(user, :calendar, primary.id,
        became_unhealthy_at: DateTime.add(DateTime.utc_now(), -15 * 24 * 3600, :second),
        consecutive_hard_failures: 5
      )

      assert :ok = IntegrationAutoPauseWorker.perform(%Oban.Job{})

      assert {:ok, %{paused_by_system_at: %DateTime{}}} =
               CalendarIntegrationQueries.get(primary.id)

      assert {:ok, profile} = ProfileQueries.get_by_user_id(user.id)
      assert profile.primary_calendar_integration_id == other.id
    end

    test "clears the primary when no other calendar can take bookings", %{user: user} do
      primary = insert(:calendar_integration, user: user, is_active: true)
      _paused = insert(:calendar_integration, user: user, is_active: false)
      {:ok, _profile} = ProfileQueries.set_primary_calendar_integration(user.id, primary.id)

      insert_unhealthy_health_row(user, :calendar, primary.id,
        became_unhealthy_at: DateTime.add(DateTime.utc_now(), -15 * 24 * 3600, :second),
        consecutive_hard_failures: 5
      )

      assert :ok = IntegrationAutoPauseWorker.perform(%Oban.Job{})

      assert {:ok, %{primary_calendar_integration_id: nil}} =
               ProfileQueries.get_by_user_id(user.id)
    end
  end

  describe "perform/1 — common behaviour" do
    test "skips already-inactive integrations", %{user: user} do
      integration = insert(:calendar_integration, user: user, is_active: false)

      old_unhealthy = DateTime.add(DateTime.utc_now(), -15 * 24 * 3600, :second)

      insert_unhealthy_health_row(user, :calendar, integration.id,
        became_unhealthy_at: old_unhealthy,
        consecutive_hard_failures: 5
      )

      assert :ok = IntegrationAutoPauseWorker.perform(%Oban.Job{})

      refute_enqueued(
        worker: EmailWorker,
        args: %{"action" => "send_integration_paused_notification"}
      )
    end

    test "a calendar already paused is not paused again on consecutive runs", %{user: user} do
      integration = insert(:calendar_integration, user: user, is_active: true)

      old_unhealthy = DateTime.add(DateTime.utc_now(), -15 * 24 * 3600, :second)

      insert_unhealthy_health_row(user, :calendar, integration.id,
        became_unhealthy_at: old_unhealthy,
        consecutive_hard_failures: 5
      )

      assert :ok = IntegrationAutoPauseWorker.perform(%Oban.Job{})
      assert :ok = IntegrationAutoPauseWorker.perform(%Oban.Job{})

      # The second run does not list the integration, so only one pause
      # notification job must exist.
      pause_jobs =
        Enum.filter(all_enqueued(worker: EmailWorker), fn job ->
          job.args["action"] == "send_integration_paused_notification" and
            job.args["integration_id"] == integration.id
        end)

      assert length(pause_jobs) == 1
    end

    test "Oban uniqueness window prevents duplicate scheduling when integration is re-activated between runs",
         %{user: user} do
      integration = insert(:calendar_integration, user: user, is_active: true)

      old_unhealthy = DateTime.add(DateTime.utc_now(), -15 * 24 * 3600, :second)

      insert_unhealthy_health_row(user, :calendar, integration.id,
        became_unhealthy_at: old_unhealthy,
        consecutive_hard_failures: 5
      )

      # First run pauses the integration and schedules the email job.
      assert :ok = IntegrationAutoPauseWorker.perform(%Oban.Job{})

      {:ok, paused} = CalendarIntegrationQueries.get(integration.id)
      assert %{is_active: true, paused_by_system_at: %DateTime{}} = paused

      # Resume it, leaving its health row as it was, so the mark is no longer
      # the guard on the second run. The Oban 90-day uniqueness window is now
      # the only mechanism that must prevent a duplicate notification job.
      {:ok, switched_off} = CalendarIntegrationActivationQueries.toggle_active(paused)
      {:ok, reactivated} = CalendarIntegrationActivationQueries.toggle_active(switched_off)
      assert %{is_active: true, paused_by_system_at: nil} = reactivated

      assert :ok = IntegrationAutoPauseWorker.perform(%Oban.Job{})

      # Still exactly one pause notification job — Oban uniqueness blocked the
      # duplicate even though the second run paused the integration again.
      pause_jobs =
        Enum.filter(all_enqueued(worker: EmailWorker), fn job ->
          job.args["action"] == "send_integration_paused_notification" and
            job.args["integration_id"] == integration.id
        end)

      assert length(pause_jobs) == 1
    end
  end
end
