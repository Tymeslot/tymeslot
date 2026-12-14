defmodule Tymeslot.Workers.ReauthOutcomeTest do
  use Tymeslot.DataCase, async: true
  @moduletag :integrations
  @moduletag :workers

  use Oban.Testing, repo: Tymeslot.Repo

  import Tymeslot.Factory

  alias Tymeslot.Integrations.Shared.ReauthHandling
  alias Tymeslot.Repo
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.ReauthOutcome

  describe "handle_reauth_required/2" do
    for {kind, factory} <- [calendar: :calendar_integration, video: :video_integration] do
      test "flags a #{kind} integration and emails its owner on the false → true transition" do
        user = insert(:user)
        integration = insert(unquote(factory), user: user, needs_reauth: false)

        assert ReauthOutcome.handle_reauth_required(integration) ==
                 {:discard, ReauthHandling.discard_reason()}

        assert Repo.reload!(integration).needs_reauth

        assert_enqueued(
          worker: EmailWorker,
          args: %{
            "action" => "send_integration_reauth_notification",
            "user_id" => user.id,
            "integration_id" => integration.id,
            "integration_type" => unquote(to_string(kind))
          }
        )
      end

      test "does not email again for a #{kind} integration already flagged" do
        integration = insert(unquote(factory), needs_reauth: true, sync_error: "Old reason.")

        assert {:discard, _reason} = ReauthOutcome.handle_reauth_required(integration)

        refute_enqueued(worker: EmailWorker)
      end
    end

    test "records the diagnosis of the cause it is given" do
      integration = insert(:calendar_integration, needs_reauth: false)

      assert {:discard, _reason} =
               ReauthOutcome.handle_reauth_required(integration, cause: :expired_grant)

      assert Repo.reload!(integration).sync_error ==
               ReauthHandling.reauth_error_message(:expired_grant)
    end

    test "discards the job when the integration's row is gone" do
      integration = insert(:calendar_integration)
      Repo.delete!(integration)

      assert ReauthOutcome.handle_reauth_required(integration) ==
               {:discard, "Integration no longer exists"}
    end

    test "answers an error, for Oban to retry, when the email cannot be queued" do
      integration = insert(:video_integration, needs_reauth: false)
      JobRefusal.refuse_inserts(JobRefusal.worker(EmailWorker))

      assert ReauthOutcome.handle_reauth_required(integration) ==
               {:error, "Failed to flag integration for reauth"}

      refute Repo.reload!(integration).needs_reauth
    end
  end

  describe "flag_for_reconnection/3" do
    test "flags the integration with the message, emails its owner and discards with the reason" do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user, needs_reauth: false)

      assert ReauthOutcome.flag_for_reconnection(integration, "Pick a calendar.", "calendar gone") ==
               {:discard, "calendar gone"}

      reloaded = Repo.reload!(integration)
      assert reloaded.needs_reauth
      assert reloaded.sync_error == "Pick a calendar."

      assert_enqueued(
        worker: EmailWorker,
        args: %{
          "action" => "send_integration_reauth_notification",
          "user_id" => user.id,
          "integration_id" => integration.id,
          "integration_type" => "calendar"
        }
      )
    end

    # Only the false → true transition is news; the sync workers can re-flag.
    test "does not email again for an integration already flagged" do
      integration = insert(:calendar_integration, needs_reauth: true, sync_error: "Old reason.")

      assert {:discard, "still gone"} =
               ReauthOutcome.flag_for_reconnection(integration, "New reason.", "still gone")

      assert Repo.reload!(integration).sync_error == "New reason."
      refute_enqueued(worker: EmailWorker)
    end

    test "discards the job when the integration's row is gone" do
      integration = insert(:calendar_integration)
      Repo.delete!(integration)

      assert ReauthOutcome.flag_for_reconnection(integration, "Pick a calendar.", "calendar gone") ==
               {:discard, "Integration no longer exists"}
    end

    test "answers an error naming the reason when the email cannot be queued" do
      integration = insert(:calendar_integration, needs_reauth: false)
      JobRefusal.refuse_inserts(JobRefusal.worker(EmailWorker))

      assert ReauthOutcome.flag_for_reconnection(integration, "Pick a calendar.", "calendar gone") ==
               {:error, "Failed to flag integration: calendar gone"}

      refute Repo.reload!(integration).needs_reauth
    end
  end
end
