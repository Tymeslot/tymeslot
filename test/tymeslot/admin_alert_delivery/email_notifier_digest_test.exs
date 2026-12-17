defmodule Tymeslot.AdminAlertDelivery.EmailNotifierDigestTest do
  # Info alerts wait for the daily digest instead of each sending an email.
  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :infrastructure
  @moduletag :unit
  @moduletag sync: [:logger, :app_env]

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.AdminAlertDelivery.DigestEntrySchema
  alias Tymeslot.Infrastructure.AdminAlerts
  alias Tymeslot.Repo
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Workers.EmailWorker

  setup do
    setup_config(:tymeslot,
      admin_alerts_impl: Tymeslot.AdminAlertDelivery.EmailNotifier,
      admin_alerts_enabled: true,
      admin_alert_email: "ops@example.com"
    )
  end

  describe "an info alert" do
    test "creates a digest entry and enqueues no email" do
      assert :ok =
               AdminAlerts.send_alert(:integration_health_recovery, %{
                 summary: "Google sync recovered",
                 integration_id: 7
               })

      assert all_enqueued(worker: EmailWorker) == []

      assert [entry] = Repo.all(DigestEntrySchema)
      assert entry.alert_type == "integration_health_recovery"
      assert entry.category == "System"
      assert entry.message == "Google sync recovered"
      assert entry.occurrences == 1
      assert entry.metadata["integration_id"] == 7
    end

    test "is still logged at once" do
      LogCapture.with_capture([logger_level: :info], fn ->
        AdminAlerts.send_alert(:integration_health_recovery, %{summary: "Google sync recovered"})
      end)

      assert %{level: :info} = LogCapture.await_log("ADMIN ALERT")
    end

    test "stores only scrubbed metadata" do
      assert :ok =
               AdminAlerts.send_alert(:integration_health_recovery, %{
                 summary: "Recovered for alice@example.com",
                 owner_email: "alice@example.com"
               })

      [entry] = Repo.all(DigestEntrySchema)
      refute inspect(entry) =~ "alice@example.com"
      assert entry.metadata["owner_email_masked"] == "a***@example.com"
      assert entry.message == "Recovered for a***@example.com"
    end
  end

  # An info alert the dedup key would suppress as an email collapses into the
  # entry already waiting, counting the repeat instead of adding a row.
  describe "deduplication" do
    test "an identical info alert raises the count of the waiting entry" do
      metadata = %{summary: "Google sync recovered"}

      assert :ok = AdminAlerts.send_alert(:integration_health_recovery, metadata)
      assert :ok = AdminAlerts.send_alert(:integration_health_recovery, metadata)

      assert [%{occurrences: 2}] = Repo.all(DigestEntrySchema)
    end

    test "info alerts with different dedup keys stay separate entries" do
      assert :ok =
               AdminAlerts.send_alert(:integration_health_recovery, %{
                 summary: "Integration 1 recovered"
               })

      assert :ok =
               AdminAlerts.send_alert(:integration_health_recovery, %{
                 summary: "Integration 2 recovered"
               })

      assert length(Repo.all(DigestEntrySchema)) == 2
    end

    test "the key is the alert's dedup key, not its message" do
      # The recovery message embeds a live count; the dedup key does not.
      for count <- [3, 4] do
        assert :ok =
                 AdminAlerts.send_alert(:integration_health_recovery, %{
                   signal: "sync_failures",
                   incident_started_at: "2026-09-27T10:00:00Z",
                   summary: "#{count} integrations recovered"
                 })
      end

      assert [%{occurrences: 2, message: "4 integrations recovered"}] =
               Repo.all(DigestEntrySchema)
    end
  end

  describe "gating" do
    test "writes nothing when admin alerts are disabled" do
      with_config(:tymeslot, admin_alerts_enabled: false)

      assert :ok =
               AdminAlerts.send_alert(:integration_health_recovery, %{
                 summary: "Integration 7 recovered"
               })

      assert Repo.all(DigestEntrySchema) == []
    end

    test "writes nothing when no valid recipient is configured" do
      with_config(:tymeslot, admin_alert_email: "not-an-email")

      assert :ok =
               AdminAlerts.send_alert(:integration_health_recovery, %{
                 summary: "Integration 7 recovered"
               })

      assert Repo.all(DigestEntrySchema) == []
    end
  end

  test "a warning alert is still emailed at once" do
    assert :ok =
             AdminAlerts.send_alert(:invalid_calendar_event, %{
               summary: "Event evt_digest_001 is invalid"
             })

    assert [_job] = all_enqueued(worker: EmailWorker)
    assert Repo.all(DigestEntrySchema) == []
  end

  # The digest travels the same delivery path as an alert email, so a failure
  # delivering it must not raise an alert email that would fail the same way.
  test "an error or bounce delivering the digest never enqueues an alert email" do
    assert :ok =
             AdminAlerts.send_alert(:new_error, %{
               error_id: 21,
               job_worker: "Tymeslot.Workers.EmailWorker",
               job_action: "send_admin_alert_digest"
             })

    assert :ok =
             AdminAlerts.send_alert(:recipient_email_rejected, %{
               action: "send_admin_alert_digest",
               reason_message: "inactive"
             })

    assert all_enqueued(worker: EmailWorker) == []
    assert Repo.all(DigestEntrySchema) == []
  end
end
