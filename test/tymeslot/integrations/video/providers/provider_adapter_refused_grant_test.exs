defmodule Tymeslot.Integrations.Video.Providers.ProviderAdapterRefusedGrantTest do
  @moduledoc """
  What creating, updating and deleting a room make of a sign-in the provider
  no longer accepts: the owner is asked to reconnect, once, only when the
  grant itself is refused, and the caller gets a reason that says so.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :integrations

  import Mox

  alias Ecto.Changeset
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Video.CircuitBreaker, as: VideoCircuitBreaker
  alias Tymeslot.Integrations.Video.EventDetails
  alias Tymeslot.Integrations.Video.Rooms
  alias Tymeslot.Integrations.Video.VideoIntegrationSchema
  alias Tymeslot.TeamsOAuthHelperMock
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.ZoomOAuthHelperMock

  setup :verify_on_exit!

  setup do
    on_exit(fn -> Enum.each([:zoom, :teams], &VideoCircuitBreaker.reset/1) end)
    %{user: insert(:user)}
  end

  @operations [:create, :update, :delete]

  describe "a grant refused while refreshing the token" do
    for {provider, mock} <- [zoom: ZoomOAuthHelperMock, teams: TeamsOAuthHelperMock],
        operation <- @operations do
      test "flags #{provider} and emails the owner on #{operation}", %{user: user} do
        # Expired as stored, so the operation refreshes it before calling.
        integration =
          unquote(provider)
          |> integration(user)
          |> Changeset.change(token_expires_at: DateTime.add(DateTime.utc_now(:second), -60))
          |> Repo.update!()

        stub(unquote(mock), :validate_token, fn _config -> {:ok, :needs_refresh} end)

        expect(unquote(mock), :refresh_access_token, fn _refresh, _scope, _opts ->
          {:error, "Token refresh failed: invalid_grant"}
        end)

        assert {:error, :unauthorized} = run(unquote(operation), user, integration)
        assert_reconnect_asked(integration)
      end
    end
  end

  describe "an access token Zoom refuses" do
    setup %{user: user} do
      stub(ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)
      %{integration: integration(:zoom, user)}
    end

    for operation <- @operations do
      test "keeps the reason of a refresh that timed out on #{operation}", %{
        user: user,
        integration: integration
      } do
        zoom_answers_401()

        expect(ZoomOAuthHelperMock, :refresh_access_token, fn _refresh, _scope, _opts ->
          {:error, "Network error during token refresh: timeout"}
        end)

        assert {:error, "Network error during token refresh: timeout"} =
                 run(unquote(operation), user, integration)

        refute Repo.reload!(integration).needs_reauth
        refute_enqueued(worker: EmailWorker)
      end

      test "flags the integration when the refreshed token is refused too on #{operation}", %{
        user: user,
        integration: integration
      } do
        zoom_answers_401()

        expect(ZoomOAuthHelperMock, :refresh_access_token, fn _refresh, _scope, _opts ->
          {:ok, fresh_tokens()}
        end)

        assert {:error, :unauthorized} = run(unquote(operation), user, integration)
        assert_reconnect_asked(integration)
      end

      # Zoom retires a refresh token as it issues the next, so one that could
      # not be saved leaves the integration without a usable one.
      test "flags the integration when the rotated token cannot be saved on #{operation}", %{
        user: user,
        integration: integration
      } do
        zoom_answers_401()

        expect(ZoomOAuthHelperMock, :refresh_access_token, fn _refresh, _scope, _opts ->
          {:ok, %{fresh_tokens() | expires_at: "not a time"}}
        end)

        assert {:error, :unauthorized} = run(unquote(operation), user, integration)
        assert_reconnect_asked(integration)
      end
    end

    test "asks nothing of the owner of a disconnected integration", %{
      user: user,
      integration: integration
    } do
      # Its rooms are still being deleted after the disconnect.
      integration
      |> Changeset.change(is_active: false, deleted_at: DateTime.utc_now(:second))
      |> Repo.update!()

      zoom_answers_401()

      expect(ZoomOAuthHelperMock, :refresh_access_token, fn _refresh, _scope, _opts ->
        {:error, "Token refresh failed: invalid_grant"}
      end)

      assert {:error, :unauthorized} = run(:delete, user, integration)
      refute Repo.reload!(integration).needs_reauth
      refute_enqueued(worker: EmailWorker)
    end
  end

  defp integration(:zoom, user),
    do:
      insert(:zoom_video_integration,
        user: user,
        oauth_scope:
          "meeting:write:meeting meeting:read:meeting meeting:update:meeting meeting:delete:meeting"
      )

  defp integration(:teams, user),
    do:
      insert(:video_integration,
        user: user,
        provider: "teams",
        oauth_scope: "Calendars.ReadWrite",
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
      )

  defp run(:create, user, integration) do
    [topic: topic, start_time: start_time, end_time: end_time] = window()
    details = %EventDetails{summary: topic, start_time: start_time, end_time: end_time}
    Rooms.create_meeting_room(user.id, integration_id: integration.id, event_details: details)
  end

  defp run(:update, user, integration),
    do:
      Rooms.update_meeting_room(
        user.id,
        [integration_id: integration.id, room_id: "123"] ++ window()
      )

  defp run(:delete, user, integration),
    do: Rooms.delete_meeting_room(user.id, integration_id: integration.id, room_id: "123")

  defp window do
    start_time = DateTime.add(DateTime.utc_now(:second), 86_400)
    [topic: "Review", start_time: start_time, end_time: DateTime.add(start_time, 1800)]
  end

  defp zoom_answers_401 do
    stub(HTTPClientMock, :request, fn _verb, _url, _body, _headers, _opts ->
      {:ok, %Req.Response{status: 401, body: ~s({"code":124,"message":"Invalid access token"})}}
    end)
  end

  defp fresh_tokens,
    do: %{
      access_token: "fresh_token",
      refresh_token: "fresh_refresh",
      expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
    }

  defp assert_reconnect_asked(integration) do
    assert Repo.get!(VideoIntegrationSchema, integration.id).needs_reauth

    assert_enqueued(
      worker: EmailWorker,
      args: %{
        "action" => "send_integration_reauth_notification",
        "integration_id" => integration.id
      }
    )
  end
end
