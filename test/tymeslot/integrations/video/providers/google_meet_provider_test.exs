defmodule Tymeslot.Integrations.Video.Providers.GoogleMeetProviderTest do
  use Tymeslot.DataCase, async: true
  @moduletag :integrations

  import Mox
  import Tymeslot.Factory

  alias Tymeslot.GoogleOAuthHelperMock
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Video.Providers.GoogleMeetProvider
  alias Tymeslot.Integrations.Video.VideoIntegrationQueries
  alias Tymeslot.Integrations.Video.VideoIntegrationSchema
  alias Tymeslot.Repo

  @meet_scope "https://www.googleapis.com/auth/meetings.space.created"

  setup :verify_on_exit!

  describe "config_schema/0" do
    test "returns schema with required OAuth fields" do
      schema = GoogleMeetProvider.config_schema()

      assert schema[:access_token][:type] == :string
      assert schema[:access_token][:required] == true
      assert schema[:refresh_token][:type] == :string
      assert schema[:refresh_token][:required] == true
      assert schema[:token_expires_at][:type] == :datetime
      assert schema[:token_expires_at][:required] == true
    end
  end

  describe "validate_config/1" do
    test "returns error when access_token is missing" do
      config = %{
        refresh_token: "refresh_token",
        token_expires_at: DateTime.utc_now()
      }

      assert {:error, message} = GoogleMeetProvider.validate_config(config)
      assert String.contains?(message, "access_token")
    end

    test "returns error when refresh_token is missing" do
      config = %{
        access_token: "access_token",
        token_expires_at: DateTime.utc_now()
      }

      assert {:error, message} = GoogleMeetProvider.validate_config(config)
      assert String.contains?(message, "refresh_token")
    end

    test "returns error when token_expires_at is missing" do
      config = %{
        access_token: "access_token",
        refresh_token: "refresh_token"
      }

      assert {:error, message} = GoogleMeetProvider.validate_config(config)
      assert String.contains?(message, "token_expires_at")
    end

    test "returns :ok when all required fields present" do
      config = %{
        access_token: "access_token",
        refresh_token: "refresh_token",
        token_expires_at: DateTime.utc_now()
      }

      assert :ok = GoogleMeetProvider.validate_config(config)
    end
  end

  # Only the token endpoint is stubbed: `HTTPClientMock` has no expectation
  # here, so a test that called an API with a scope of its own would raise.
  describe "perform_connection_test/1" do
    test "passes for a grant holding the Meet scope and no Calendar one" do
      expect_refresh({:ok, "openid " <> @meet_scope})

      assert {:ok, "Google Meet connected successfully!"} =
               GoogleMeetProvider.perform_connection_test(valid_token_config())
    end

    test "asks Google about a token that has not expired, and stores the answer" do
      integration =
        insert(:video_integration,
          provider: "google_meet",
          token_expires_at: DateTime.add(DateTime.utc_now(:second), 1, :hour)
        )

      expect_refresh({:ok, @meet_scope})

      assert {:ok, _message} =
               GoogleMeetProvider.perform_connection_test(stored_config(integration))

      stored = Repo.get!(VideoIntegrationSchema, integration.id)
      assert VideoIntegrationSchema.decrypt_credentials(stored).access_token == "new_token"
      assert stored.oauth_scope == @meet_scope
    end

    test "asks for a reconnect when the grant lacks the Meet scope" do
      integration = insert(:video_integration, provider: "google_meet")

      expect_refresh({:ok, "openid https://www.googleapis.com/auth/calendar"})

      assert {:error, "Google Meet was connected without permission" <> _rest} =
               GoogleMeetProvider.perform_connection_test(stored_config(integration))

      assert Repo.get!(VideoIntegrationSchema, integration.id).needs_reauth
    end

    test "does not judge a grant whose scopes nobody names" do
      expect_refresh({:ok, nil})

      assert {:ok, _message} =
               GoogleMeetProvider.perform_connection_test(valid_token_config())
    end

    test "fails when Google has revoked the grant, whatever the stored expiry says" do
      expect_refresh({:error, "Token refresh failed: invalid_grant"})

      assert {:error, "Connection test failed: Token refresh failed: invalid_grant"} =
               GoogleMeetProvider.perform_connection_test(valid_token_config())
    end
  end

  defp stored_config(integration) do
    decrypted = VideoIntegrationSchema.decrypt_credentials(integration)
    GoogleMeetProvider.build_config(integration, decrypted, [])
  end

  defp expect_refresh(answer) do
    expect(GoogleOAuthHelperMock, :refresh_access_token, fn _refresh_token, _scope, _opts ->
      with {:ok, scope} <- answer do
        {:ok,
         %{
           access_token: "new_token",
           refresh_token: "refresh_token",
           expires_at: DateTime.add(DateTime.utc_now(:second), 1, :hour),
           scope: scope
         }}
      end
    end)
  end

  describe "create_join_url/5" do
    # Meet has no per-person join link, and `authuser=<email>` sends anyone not
    # signed in under that exact address to a Google sign-in page instead of
    # the room, so both roles must get the untouched meeting URL.
    for role <- ["organizer", "participant"] do
      test "returns the plain meeting URL for the #{role} role" do
        room_data = %{meeting_url: "https://meet.google.com/abc-defg-hij"}

        assert GoogleMeetProvider.create_join_url(
                 room_data,
                 "John Doe",
                 "john@example.com",
                 unquote(role),
                 DateTime.utc_now()
               ) == {:ok, "https://meet.google.com/abc-defg-hij"}
      end
    end

    test "returns error when meeting_url is missing" do
      room_data = %{room_id: "abc-defg-hij", meeting_url: nil}
      meeting_time = DateTime.utc_now()

      assert {:error, message} =
               GoogleMeetProvider.create_join_url(
                 room_data,
                 "User",
                 "user@example.com",
                 "attendee",
                 meeting_time
               )

      assert String.contains?(message, "Missing meeting URL")
    end
  end

  describe "extract_room_id/1" do
    test "extracts room ID from valid Google Meet URL" do
      meeting_url = "https://meet.google.com/abc-defg-hij"

      assert GoogleMeetProvider.extract_room_id(meeting_url) == "abc-defg-hij"
    end

    test "handles URL with query parameters" do
      meeting_url = "https://meet.google.com/xyz-abcd-efg?authuser=user@example.com"

      assert GoogleMeetProvider.extract_room_id(meeting_url) == "xyz-abcd-efg"
    end

    test "returns nil for non-Google Meet URL" do
      assert GoogleMeetProvider.extract_room_id("https://example.com/meeting/123456") == nil
    end

    test "returns nil for malformed Google Meet URL" do
      assert GoogleMeetProvider.extract_room_id("https://meet.google.com/") == nil
    end

    test "extracts path segment even for non-standard format" do
      # The function extracts the path segment without validating format
      assert GoogleMeetProvider.extract_room_id("https://meet.google.com/invalid") == "invalid"
    end

    test "handles nil input" do
      assert GoogleMeetProvider.extract_room_id(nil) == nil
    end

    test "handles empty string" do
      assert GoogleMeetProvider.extract_room_id("") == nil
    end
  end

  describe "delete_meeting_room/2 reauth flagging" do
    test "flags the integration on a 401 from the Meet API" do
      integration =
        insert(:video_integration,
          provider: "google_meet",
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        )

      config =
        Map.merge(valid_token_config(), %{
          integration_id: integration.id,
          user_id: integration.user_id
        })

      expect(HTTPClientMock, :request, fn :post, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 401, body: "Unauthorized"}}
      end)

      assert {:error, {:http_error, 401, _message}} =
               GoogleMeetProvider.delete_meeting_room("space-id", config)

      assert Repo.reload!(integration).needs_reauth
    end
  end

  describe "create_meeting_room/1 reauth flagging" do
    test "flags the integration as needs_reauth on a 401 from the Meet API" do
      user = insert(:user)

      {:ok, integration} =
        VideoIntegrationQueries.create(%{
          user_id: user.id,
          name: "Google Meet",
          provider: "google_meet",
          access_token: "valid_token",
          refresh_token: "refresh_token",
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
          oauth_scope: "https://www.googleapis.com/auth/calendar"
        })

      config = %{
        access_token: "valid_token",
        refresh_token: "refresh_token",
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
        integration_id: integration.id,
        user_id: user.id,
        oauth_scope: "https://www.googleapis.com/auth/calendar"
      }

      expect(HTTPClientMock, :request, fn :post, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 401, body: "Unauthorized"}}
      end)

      assert {:error, _message} = GoogleMeetProvider.create_meeting_room(config)

      flagged = Repo.get(VideoIntegrationSchema, integration.id)
      assert flagged.needs_reauth == true
      assert flagged.sync_error =~ "reconnect"
    end

    test "does not crash on a 401 when integration_id/user_id are absent" do
      config = valid_token_config()

      expect(HTTPClientMock, :request, fn :post, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 401, body: "Unauthorized"}}
      end)

      assert {:error, _message} = GoogleMeetProvider.create_meeting_room(config)
    end
  end

  defp valid_token_config do
    %{
      access_token: "valid_token",
      refresh_token: "refresh_token",
      token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
    }
  end
end
