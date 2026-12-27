defmodule Tymeslot.Telegram.RecentAuthTest do
  @moduledoc """
  An integration sends every booking's attendee details to a Telegram chat,
  so everything that decides which chat that is needs a recent sign-in
  (`Tymeslot.Auth.RecentAuth`): creating an own-bot integration, changing its
  chat or bot token, and each step that issues a link token. A refusal leaves
  the row as it was and issues no token. Changes that send nothing elsewhere
  need none.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :telegram
  @moduletag :security

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Telegram
  alias Tymeslot.Telegram.TelegramIntegrationSchema

  @bot_token "1234567890:ABCdefGHIjklMNOpqrSTUvwxyz123456789"
  @other_token "9876543210:ZYXwvuTSRqpoNMLkjiHGFedcba987654321"

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      telegram_notifications_allowed: true,
      telegram_shared_bot: false
    )

    %{user: insert(:user)}
  end

  # A token for a session that signed in an hour ago: still valid, no longer
  # recent.
  defp lapsed_auth(user) do
    token = recent_session_token(user)
    age_sessions(user)
    [session_token: token]
  end

  defp reload(integration), do: Repo.get!(TelegramIntegrationSchema, integration.id)

  describe "an own-bot integration" do
    setup %{user: user} do
      %{integration: insert(:telegram_integration, user: user, chat_id: "100001")}
    end

    test "create_integration/3 refuses a lapsed or missing sign-in and writes nothing",
         %{user: user} do
      attrs = %{
        name: "Bot",
        bot_token: @bot_token,
        chat_id: "200002",
        events: ["meeting.created"]
      }

      for opts <- [lapsed_auth(user), []] do
        assert Telegram.create_integration(user.id, attrs, opts) ==
                 {:error, :reauthentication_required}
      end

      assert [_existing_only] = Telegram.list_integrations(user.id)
    end

    test "create_integration/3 sends its test only once the sign-in has passed",
         %{user: user} do
      attrs = %{name: "Bot", bot_token: @bot_token, chat_id: "200002", events: []}

      assert Telegram.create_integration(user.id, attrs, [test_first: true] ++ lapsed_auth(user)) ==
               {:error, :reauthentication_required}

      expect(Tymeslot.HTTPClientMock, :post, fn url, body, _headers, _opts ->
        assert url =~ @bot_token
        assert body =~ "200002"
        {:ok, %{status: 200, body: ~s({"ok":true,"result":{}})}}
      end)

      assert {:ok, %{chat_id: "200002"}} =
               Telegram.create_integration(
                 user.id,
                 attrs,
                 [test_first: true] ++ recent_auth(user)
               )
    end

    test "create_integration/3 saves nothing when the test fails", %{user: user} do
      attrs = %{name: "Bot", bot_token: @bot_token, chat_id: "200002", events: []}

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %{status: 400, body: ~s({"ok":false,"description":"Bad Request: chat not found"})}}
      end)

      assert {:error, {:api_error, 400, _description}} =
               Telegram.create_integration(
                 user.id,
                 attrs,
                 [test_first: true] ++ recent_auth(user)
               )

      assert [_existing_only] = Telegram.list_integrations(user.id)
    end

    test "update_integration/3 refuses a new chat or bot token without a recent sign-in",
         %{user: user, integration: integration} do
      opts = lapsed_auth(user)

      for attrs <- [%{chat_id: "666"}, %{"chat_id" => "666"}, %{bot_token: @other_token}] do
        assert Telegram.update_integration(integration, attrs, opts) ==
                 {:error, :reauthentication_required}
      end

      stored = reload(integration)
      assert stored.chat_id == "100001"
      assert TelegramIntegrationSchema.decrypt_token(stored).bot_token == @bot_token
    end

    test "update_integration/3 saves a new chat with a recent sign-in",
         %{user: user, integration: integration} do
      assert {:ok, %{chat_id: "200002"}} =
               Telegram.update_integration(integration, %{chat_id: "200002"}, recent_auth(user))
    end

    test "renaming, changing the events or resending the same chat and token needs none",
         %{user: user, integration: integration} do
      age_sessions(user)

      assert {:ok, updated} =
               Telegram.update_integration(integration, %{
                 name: "Renamed",
                 events: ["meeting.cancelled"],
                 chat_id: "100001",
                 bot_token: @bot_token
               })

      assert {updated.name, updated.events, updated.chat_id} ==
               {"Renamed", ["meeting.cancelled"], "100001"}
    end

    test "toggling and deleting need none", %{user: user, integration: integration} do
      age_sessions(user)

      assert {:ok, %{is_active: false} = toggled} =
               Telegram.set_integration_active(integration, false)

      assert {:ok, _deleted} = Telegram.delete_integration(toggled)
      assert Telegram.list_integrations(user.id) == []
    end
  end

  describe "the shared bot's link flow" do
    setup %{user: user} do
      with_scoped_config(:tymeslot, telegram_shared_bot: true)

      %{
        integration:
          insert(:telegram_integration,
            user: user,
            bot_mode: :shared,
            bot_token_encrypted: nil,
            chat_id: "100001"
          )
      }
    end

    test "start_link_flow/2 refuses a lapsed or missing sign-in and writes no stub",
         %{user: user} do
      for opts <- [lapsed_auth(user), []] do
        assert Telegram.start_link_flow(user.id, opts) == {:error, :reauthentication_required}
      end

      assert [%{chat_id: "100001"}] = Telegram.list_integrations(user.id)
    end

    test "reconnect_integration/2 refuses a lapsed sign-in and keeps the linked chat",
         %{user: user, integration: integration} do
      assert Telegram.reconnect_integration(integration, lapsed_auth(user)) ==
               {:error, :reauthentication_required}

      assert %{chat_id: "100001", link_token_hash: nil} = reload(integration)
    end

    # Disconnecting needs no sign-in, so the token is what has to: a chat
    # links to a disconnected integration by it.
    test "refresh_link_token/2 refuses a lapsed sign-in and issues no token",
         %{user: user, integration: integration} do
      {:ok, disconnected} = Telegram.disconnect_integration(integration)

      assert Telegram.refresh_link_token(disconnected, lapsed_auth(user)) ==
               {:error, :reauthentication_required}

      assert reload(integration).link_token_hash == nil
    end

    test "refresh_link_token/2 issues a token the bot accepts with a recent sign-in",
         %{user: user, integration: integration} do
      {:ok, disconnected} = Telegram.disconnect_integration(integration)

      assert {:ok, token} = Telegram.refresh_link_token(disconnected, recent_auth(user))
      assert {:ok, %{chat_id: "300003"}} = Telegram.handle_start_payload(token, "300003")
    end

    test "renaming a linked chat, disconnecting and deleting need none",
         %{user: user, integration: integration} do
      age_sessions(user)

      assert {:ok, %{name: "Renamed"} = renamed} =
               Telegram.update_integration(integration, %{name: "Renamed", chat_id: "666"})

      assert renamed.chat_id == "100001"
      assert {:ok, %{chat_id: nil} = disconnected} = Telegram.disconnect_integration(renamed)
      assert {:ok, _deleted} = Telegram.delete_integration(disconnected)
    end
  end
end
