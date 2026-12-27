defmodule Tymeslot.TelegramChannelTelemetryTest do
  @moduledoc """
  A Telegram integration being connected or switched off is reported, with
  the reason when the system did it.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :telegram
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Telegram
  alias Tymeslot.Test.TelemetryCapture

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      telegram_notifications_allowed: true,
      telegram_shared_bot: false,
      environment: :test
    )

    :ok
  end

  setup do
    %{ref: TelemetryCapture.attach([[:tymeslot, :automation, :channel_changed]])}
  end

  test "a new integration with its chat is connected", %{ref: ref} do
    user = insert(:user)

    attrs = %{
      name: "Test Bot",
      bot_token: "1234567890:ABCdefGHIjklMNOpqrSTUvwxyz123456789",
      chat_id: "123456789",
      events: ["meeting.created"]
    }

    assert {:ok, _integration} = Telegram.create_integration(user.id, attrs, recent_auth(user))

    assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                     %{channel: :telegram, change: :connected, reason: :none}}
  end

  test "the owner pausing and resuming is disabled, then connected", %{ref: ref} do
    integration = insert(:telegram_integration, is_active: true)

    assert {:ok, paused} = Telegram.set_integration_active(integration, false)

    assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                     %{channel: :telegram, change: :disabled, reason: :none}}

    assert {:ok, _resumed} = Telegram.set_integration_active(paused, true)

    assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                     %{channel: :telegram, change: :connected, reason: :none}}
  end

  test "asking for the state it is in already reports nothing", %{ref: ref} do
    integration = insert(:telegram_integration, is_active: true)

    assert {:ok, %{is_active: true}} = Telegram.set_integration_active(integration, true)

    refute_received {[:tymeslot, :automation, :channel_changed], ^ref, _, _}
  end

  test "a switch that is refused reports nothing", %{ref: ref} do
    integration = insert(:telegram_integration, chat_id: nil)

    assert {:error, :invalid_state} = Telegram.set_integration_active(integration, false)

    refute_received {[:tymeslot, :automation, :channel_changed], ^ref, _, _}
  end

  test "re-enabling an auto-disabled integration is connected", %{ref: ref} do
    integration =
      insert(:telegram_integration,
        is_active: false,
        disabled_at: DateTime.utc_now(),
        disabled_reason: "failures",
        failure_count: 10
      )

    assert {:ok, _reenabled} = Telegram.reenable_integration(integration)

    assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                     %{channel: :telegram, change: :connected, reason: :none}}
  end

  test "linking a chat through the bot is connected", %{ref: ref} do
    token = Telegram.generate_link_token()

    insert(:telegram_integration,
      chat_id: nil,
      bot_mode: :shared,
      link_token: token,
      link_token_issued_at: DateTime.utc_now(:second)
    )

    assert {:ok, _updated} = Telegram.handle_start_payload(token, "999888777")

    assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                     %{channel: :telegram, change: :connected, reason: :none}}
  end

  test "a token for an integration that already has a chat links nothing and reports nothing",
       %{ref: ref} do
    token = Telegram.generate_link_token()

    insert(:telegram_integration,
      chat_id: "123456",
      bot_mode: :shared,
      link_token: token,
      link_token_issued_at: DateTime.utc_now(:second)
    )

    assert {:error, :not_found} = Telegram.handle_start_payload(token, "999888777")

    refute_received {[:tymeslot, :automation, :channel_changed], ^ref, _, _}
  end

  test "linking a chat to an integration its owner has paused reports nothing", %{ref: ref} do
    token = Telegram.generate_link_token()

    insert(:telegram_integration,
      chat_id: nil,
      is_active: false,
      bot_mode: :shared,
      link_token: token,
      link_token_issued_at: DateTime.utc_now(:second)
    )

    assert {:ok, %{chat_id: "999888777"}} = Telegram.handle_start_payload(token, "999888777")

    refute_received {[:tymeslot, :automation, :channel_changed], ^ref, _, _}
  end

  test "a token the bot refuses links nothing and reports nothing", %{ref: ref} do
    assert {:error, _reason} = Telegram.handle_start_payload("unknown", "999888777")

    refute_received {[:tymeslot, :automation, :channel_changed], ^ref, _, _}
  end

  test "unlinking the chat is disabled by its owner", %{ref: ref} do
    integration = insert(:telegram_integration, bot_mode: :shared, chat_id: "123456")

    assert {:ok, _updated} = Telegram.disconnect_integration(integration)

    assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                     %{channel: :telegram, change: :disabled, reason: :none}}
  end

  test "unlinking an integration that has no chat reports nothing", %{ref: ref} do
    integration = insert(:telegram_integration, bot_mode: :shared, chat_id: nil)

    assert {:ok, _updated} = Telegram.disconnect_integration(integration)

    refute_received {[:tymeslot, :automation, :channel_changed], ^ref, _, _}
  end

  test "unlinking an integration its owner had paused reports nothing more", %{ref: ref} do
    integration =
      insert(:telegram_integration, bot_mode: :shared, chat_id: "123456", is_active: false)

    assert {:ok, %{chat_id: nil}} = Telegram.disconnect_integration(integration)

    refute_received {[:tymeslot, :automation, :channel_changed], ^ref, _, _}
  end

  test "two deliveries failing for good together disable it once", %{ref: ref} do
    integration = insert(:telegram_integration)

    assert {:ok, _disabled} = Telegram.auto_disable(integration, "bot_blocked")
    assert {:ok, still_disabled} = Telegram.auto_disable(integration, "too_many_failures")

    assert %{status: :auto_disabled, disabled_reason: "bot_blocked"} = still_disabled

    assert_received {[:tymeslot, :automation, :channel_changed], ^ref, _, %{reason: :bot_blocked}}
    refute_received {[:tymeslot, :automation, :channel_changed], ^ref, _, _}
  end

  test "reconnecting reports nothing until the new chat is linked", %{ref: ref} do
    integration = insert(:telegram_integration, bot_mode: :shared, chat_id: "123456")

    assert {:ok, _updated, _deep_link} =
             Telegram.reconnect_integration(integration, recent_auth(integration.user_id))

    refute_received {[:tymeslot, :automation, :channel_changed], ^ref, _, _}
  end

  test "deleting an integration is removed", %{ref: ref} do
    integration = insert(:telegram_integration)

    assert {:ok, _deleted} = Telegram.delete_integration(integration)

    assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                     %{channel: :telegram, change: :removed, reason: :none}}
  end

  for {reason, tag} <- [
        {"too_many_failures", :failure_limit},
        {"invalid_token", :token_revoked},
        {"bot_blocked", :bot_blocked},
        {"bot_kicked", :channel_not_found},
        {"chat_unreachable", :channel_not_found},
        {"an_error_nobody_listed", :other}
      ] do
    test "auto-disabling for #{reason} is reported as #{tag}", %{ref: ref} do
      integration = insert(:telegram_integration)

      assert {:ok, _disabled} = Telegram.auto_disable(integration, unquote(reason))

      assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                       %{channel: :telegram, change: :disabled, reason: unquote(tag)}}
    end
  end
end
