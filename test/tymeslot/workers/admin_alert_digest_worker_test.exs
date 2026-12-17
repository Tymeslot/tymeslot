defmodule Tymeslot.Workers.AdminAlertDigestWorkerTest do
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :infrastructure
  @moduletag :emails

  import Mox
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.AdminAlertDelivery.DigestEntrySchema
  alias Tymeslot.Emails.EmailService
  alias Tymeslot.EmailServiceMock
  alias Tymeslot.Infrastructure.AdminAlerts
  alias Tymeslot.Repo
  alias Tymeslot.Workers.AdminAlertDigestWorker
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot,
      admin_alerts_impl: Tymeslot.AdminAlertDelivery.EmailNotifier,
      admin_alerts_enabled: true,
      admin_alert_email: "ops@example.com"
    )
  end

  defp recovery(id) do
    AdminAlerts.send_alert(:integration_health_recovery, %{summary: "Integration #{id} recovered"})
  end

  defp rejection do
    AdminAlerts.send_alert(:recipient_email_rejected, %{
      meeting_id: 3,
      reason_message: "mailbox inactive"
    })
  end

  defp digest_jobs do
    Enum.filter(
      all_enqueued(worker: EmailWorker),
      &(&1.args["action"] == "send_admin_alert_digest")
    )
  end

  describe "with waiting entries" do
    test "hands one email carrying every entry to the email worker and empties the table" do
      recovery(1)
      recovery(2)
      recovery(2)

      assert :ok = perform_job(AdminAlertDigestWorker, %{})

      assert [job] = digest_jobs()
      assert job.args["recipient"] == "ops@example.com"
      assert job.max_attempts == 20

      messages = Enum.map(job.args["entries"], & &1["message"])

      assert Enum.sort(messages) == [
               "Integration 1 recovered",
               "Integration 2 recovered"
             ]

      assert %{"occurrences" => 2} =
               Enum.find(job.args["entries"], &(&1["message"] =~ "Integration 2"))

      assert Repo.all(DigestEntrySchema) == []
    end

    test "the handed-off job delivers the digest email to the operator" do
      stub(EmailServiceMock, :send_admin_alert_digest, &EmailService.send_admin_alert_digest/2)

      recovery(1)
      rejection()

      assert :ok = perform_job(AdminAlertDigestWorker, %{})
      [job] = digest_jobs()

      assert :ok = perform_job(EmailWorker, job.args)

      assert_received {:email, email}
      assert email.to == [{"Tymeslot Operator", "ops@example.com"}]
      assert email.subject == "[INFO] Tymeslot: daily digest (2 alerts)"
      assert email.text_body =~ "Integration 1 recovered"
      assert email.text_body =~ "mailbox inactive"
      assert email.html_body =~ "mailbox inactive"
    end

    test "a failed send retries the job, which still carries every entry" do
      expect(EmailServiceMock, :send_admin_alert_digest, fn _recipient, _digest ->
        {:error, "SMTP unavailable"}
      end)

      recovery(1)
      assert :ok = perform_job(AdminAlertDigestWorker, %{})
      [job] = digest_jobs()

      assert {:error, _reason} = perform_job(EmailWorker, job.args)
      assert [%{"message" => "Integration 1 recovered"}] = job.args["entries"]

      # The digest retries on the admin alert schedule, not the five quick
      # attempts of an ordinary email.
      assert EmailWorker.backoff(%{job | attempt: 3}) == 240
    end
  end

  test "sends nothing when no entry is waiting" do
    assert :ok = perform_job(AdminAlertDigestWorker, %{})

    assert all_enqueued(worker: EmailWorker) == []
  end

  # A day with more distinct info alerts than one email should carry lists the
  # oldest and counts the rest by type, and the table is still emptied: it
  # stays bounded however many alerts arrive.
  test "caps the entries in one email and counts the rest by type" do
    for id <- 1..103, do: recovery(id)
    rejection()

    assert :ok = perform_job(AdminAlertDigestWorker, %{})

    [job] = digest_jobs()
    assert length(job.args["entries"]) == 100

    assert job.args["omitted"] == %{
             "integration_health_recovery" => 3,
             "recipient_email_rejected" => 1
           }

    assert Repo.all(DigestEntrySchema) == []
  end

  describe "gating" do
    test "drops waiting entries without an email once alerts are switched off" do
      recovery(1)
      with_scoped_config(:tymeslot, admin_alerts_enabled: false)

      assert :ok = perform_job(AdminAlertDigestWorker, %{})

      assert all_enqueued(worker: EmailWorker) == []
      assert Repo.all(DigestEntrySchema) == []
    end

    test "keeps waiting entries while no valid recipient is configured" do
      recovery(1)
      with_scoped_config(:tymeslot, admin_alert_email: "")

      assert :ok = perform_job(AdminAlertDigestWorker, %{})

      assert all_enqueued(worker: EmailWorker) == []
      assert [_entry] = Repo.all(DigestEntrySchema)
    end
  end
end
