defmodule Tymeslot.Integrations.Video.NeedsReauthTest do
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo
  @moduletag :integrations

  import Tymeslot.Factory

  alias Tymeslot.Integrations.Video.NeedsReauth
  alias Tymeslot.Integrations.Video.Providers.ZoomProvider.Reauth, as: ZoomReauth
  alias Tymeslot.Integrations.Video.VideoIntegrationQueries
  alias Tymeslot.Repo
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.Workers.EmailWorker

  describe "flag/2" do
    test "records the reason the account owner reads on the dashboard" do
      %{integration: integration, config: config} =
        setup_integration_config()

      assert :ok =
               NeedsReauth.flag(config,
                 label: "Zoom",
                 event: "zoom_missing_scope",
                 message: "Zoom is missing the permission needed to reschedule meetings."
               )

      reloaded = Repo.reload!(integration)
      assert reloaded.needs_reauth

      assert reloaded.sync_error ==
               "Zoom is missing the permission needed to reschedule meetings."
    end

    test "emails the owner, since the badge only reaches people who open the dashboard" do
      %{user: user, integration: integration, config: config} =
        setup_integration_config()

      assert :ok =
               NeedsReauth.flag(config,
                 label: "Zoom",
                 event: "zoom_token_revoked",
                 message: "Zoom access was revoked."
               )

      assert_enqueued(
        worker: EmailWorker,
        args: %{
          "action" => "send_integration_reauth_notification",
          "user_id" => user.id,
          "integration_id" => integration.id,
          "integration_type" => "video"
        }
      )
    end

    test "does not email again for an integration already flagged" do
      %{config: config} = setup_integration_config()

      opts = [label: "Zoom", event: "zoom_missing_scope", message: "First diagnosis."]
      assert :ok = NeedsReauth.flag(config, opts)

      # Clear the queue rather than draining it: deleting the first job means
      # Oban's uniqueness window cannot be what suppresses a second insert, so
      # the assertion below tests the transition guard itself.
      Repo.delete_all(Oban.Job)
      refute_enqueued(worker: EmailWorker)

      assert :ok =
               NeedsReauth.flag(config,
                 label: "Zoom",
                 event: "zoom_token_revoked",
                 message: "Second diagnosis."
               )

      refute_enqueued(worker: EmailWorker)
    end

    test "still records the newer diagnosis when re-flagging" do
      %{integration: integration, config: config} =
        setup_integration_config()

      assert :ok =
               NeedsReauth.flag(config,
                 label: "Zoom",
                 event: "zoom_missing_scope",
                 message: "First diagnosis."
               )

      assert :ok =
               NeedsReauth.flag(config,
                 label: "Zoom",
                 event: "zoom_token_revoked",
                 message: "Second diagnosis."
               )

      assert Repo.reload!(integration).sync_error == "Second diagnosis."
    end

    test "counts a new flag under the cause the caller gave" do
      ref = TelemetryCapture.attach([[:tymeslot, :integration, :reauth_required]])
      %{config: config} = setup_integration_config()

      assert :ok =
               NeedsReauth.flag(config,
                 label: "Zoom",
                 event: "zoom_token_revoked",
                 cause: :expired_grant,
                 message: "Zoom access was revoked."
               )

      assert_received {[:tymeslot, :integration, :reauth_required], ^ref, %{count: 1},
                       %{kind: :video, provider: :zoom, cause: :expired_grant}}
    end

    test "counts a flag whose caller gave no cause as other" do
      ref = TelemetryCapture.attach([[:tymeslot, :integration, :reauth_required]])
      %{config: config} = setup_integration_config()

      assert :ok =
               NeedsReauth.flag(config,
                 label: "Zoom",
                 event: "zoom_token_revoked",
                 message: "Zoom access was revoked."
               )

      assert_received {[:tymeslot, :integration, :reauth_required], ^ref, %{count: 1},
                       %{kind: :video, provider: :zoom, cause: :other}}
    end

    test "Zoom reports a revoked grant and a missing scope under their own causes" do
      ref = TelemetryCapture.attach([[:tymeslot, :integration, :reauth_required]])
      %{integration: revoked, config: revoked_config} = setup_integration_config()

      assert :ok = ZoomReauth.flag_revoked_token(revoked_config)

      assert_received {[:tymeslot, :integration, :reauth_required], ^ref, %{count: 1},
                       %{kind: :video, provider: :zoom, cause: :expired_grant}}

      assert Repo.reload!(revoked).needs_reauth

      %{config: scope_config} = setup_integration_config()

      assert :ok = ZoomReauth.flag_missing_scope(scope_config, :write)

      assert_received {[:tymeslot, :integration, :reauth_required], ^ref, %{count: 1},
                       %{kind: :video, provider: :zoom, cause: :missing_scope}}
    end

    test "does nothing when the integration cannot be found" do
      config = %{integration_id: 0, user_id: 0}

      assert :ok =
               NeedsReauth.flag(config,
                 label: "Zoom",
                 event: "zoom_missing_scope",
                 message: "Gone."
               )

      refute_enqueued(worker: EmailWorker)
    end
  end

  defp setup_integration_config do
    user = insert(:user)

    {:ok, integration} =
      VideoIntegrationQueries.create(%{
        user_id: user.id,
        name: "Zoom",
        provider: "zoom",
        access_token: "db-token",
        refresh_token: "db-refresh",
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
        oauth_scope: "meeting:write:meeting"
      })

    config = %{integration_id: integration.id, user_id: user.id}

    %{user: user, integration: integration, config: config}
  end
end
