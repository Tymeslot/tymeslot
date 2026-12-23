defmodule Tymeslot.SlackChannelTelemetryTest do
  @moduledoc """
  A Slack integration being connected or switched off is reported, with the
  reason when the system did it.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :slack
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Slack
  alias Tymeslot.Test.TelemetryCapture

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      slack_notifications_allowed: true,
      http_client_module: Tymeslot.HTTPClientMock,
      environment: :test
    )

    :ok
  end

  setup do
    %{ref: TelemetryCapture.attach([[:tymeslot, :automation, :channel_changed]])}
  end

  test "a new webhook-URL integration is connected", %{ref: ref} do
    user = insert(:user)

    assert {:ok, _integration} =
             Slack.create_webhook_integration(
               user.id,
               %{
                 name: "Team channel",
                 webhook_url: "https://hooks.slack.com/services/TABC123/BABC123/sometoken123",
                 events: ["meeting.created"]
               },
               recent_auth(user.id)
             )

    assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                     %{channel: :slack, change: :connected, reason: :none}}
  end

  test "an installed workspace is connected once its channel is chosen, not before",
       %{ref: ref} do
    user = insert(:user)

    {:ok, stub} =
      Slack.complete_oauth(user.id, %{bot_token: "xoxb-new", team_id: "T1", team_name: "Acme"})

    refute_received {[:tymeslot, :automation, :channel_changed], ^ref, _, _}

    assert {:ok, _active} =
             Slack.set_channel(
               stub,
               %{channel_id: "C42", channel_name: "#booking"},
               recent_auth(user)
             )

    assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                     %{channel: :slack, change: :connected, reason: :none}}
  end

  test "the owner pausing and resuming is disabled, then connected", %{ref: ref} do
    integration = insert(:slack_integration, is_active: true)

    assert {:ok, paused} = Slack.set_integration_active(integration, false)

    assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                     %{channel: :slack, change: :disabled, reason: :none}}

    assert {:ok, _resumed} = Slack.set_integration_active(paused, true)

    assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                     %{channel: :slack, change: :connected, reason: :none}}
  end

  test "re-enabling an auto-disabled integration is connected", %{ref: ref} do
    integration =
      insert(:slack_integration,
        is_active: false,
        disabled_at: DateTime.utc_now(),
        disabled_reason: "Too many consecutive failures: channel_not_found",
        failure_count: 10
      )

    assert {:ok, _reenabled} = Slack.reenable_integration(integration)

    assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                     %{channel: :slack, change: :connected, reason: :none}}
  end

  test "disconnecting is disabled by its owner", %{ref: ref} do
    integration = insert(:slack_integration, app_mode: :oauth, channel_id: "C9")

    assert {:ok, _disconnected} = Slack.disconnect(integration)

    assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                     %{channel: :slack, change: :disabled, reason: :none}}
  end

  test "disconnecting one its owner had paused reports nothing more", %{ref: ref} do
    integration =
      insert(:slack_integration, app_mode: :oauth, channel_id: "C9", is_active: false)

    assert {:ok, %{channel_id: nil}} = Slack.disconnect(integration)

    refute_received {[:tymeslot, :automation, :channel_changed], ^ref, _, _}
  end

  test "two deliveries failing for good together disable it once", %{ref: ref} do
    integration = insert(:slack_integration)

    assert {:ok, _disabled} = Slack.auto_disable(integration, "token_revoked")

    assert {:ok, %{is_active: false, disabled_reason: "token_revoked"}} =
             Slack.auto_disable(integration, "channel_not_found")

    assert_received {[:tymeslot, :automation, :channel_changed], ^ref, _,
                     %{reason: :token_revoked}}

    refute_received {[:tymeslot, :automation, :channel_changed], ^ref, _, _}
  end

  test "deleting an integration is removed", %{ref: ref} do
    integration = insert(:slack_integration)

    assert {:ok, _deleted} = Slack.delete_integration(integration)

    assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                     %{channel: :slack, change: :removed, reason: :none}}
  end

  for {error, kind} <- [
        {"token_revoked", :token_revoked},
        {"account_inactive", :account_inactive},
        {"channel_not_found", :channel_not_found},
        {"webhook_url_revoked", :webhook_url_revoked}
      ] do
    test "Slack refusing with #{error} disables it for that reason", %{ref: ref} do
      integration = insert(:slack_integration)

      assert {:ok, _disabled} = Slack.auto_disable(integration, unquote(error))

      assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                       %{channel: :slack, change: :disabled, reason: unquote(kind)}}
    end
  end

  test "reaching the failure limit disables it for that reason", %{ref: ref} do
    # One below the limit of ten.
    integration = insert(:slack_integration, failure_count: 9)

    assert {:ok, %{is_active: false}} = Slack.record_failure(integration, "internal_error")

    assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                     %{channel: :slack, change: :disabled, reason: :failure_limit}}
  end

  test "a failure below the limit changes nothing", %{ref: ref} do
    integration = insert(:slack_integration, failure_count: 0)

    assert {:ok, %{is_active: true}} = Slack.record_failure(integration, "internal_error")

    refute_received {[:tymeslot, :automation, :channel_changed], ^ref, _, _}
  end
end
