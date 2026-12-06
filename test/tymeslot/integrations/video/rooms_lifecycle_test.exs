defmodule Tymeslot.Integrations.Video.RoomsLifecycleTest do
  @moduledoc """
  Tests for the video room lifecycle: creating, updating, and deleting rooms
  against a configured provider integration.
  """

  # Not async: several tests here induce real Zoom video-breaker failures
  # (VideoCircuitBreaker is an application-wide singleton keyed by provider),
  # so this module needs the DataCase-wide breaker reset that only runs
  # between non-async modules.
  use Tymeslot.DataCase, async: false
  @moduletag :integrations
  @moduletag sync: [:logger, :telemetry]

  import Mox
  import Tymeslot.Factory

  setup :verify_on_exit!

  alias Tymeslot.Integrations.Video.MeetingContext
  alias Tymeslot.Integrations.Video.Providers.MiroTalkProvider
  alias Tymeslot.Integrations.Video.RoomData
  alias Tymeslot.Integrations.Video.Rooms
  alias Tymeslot.Integrations.Video.VideoIntegrationQueries
  alias Tymeslot.Integrations.Video.VideoIntegrationSchema
  alias Tymeslot.Repo
  alias Tymeslot.Test.LogCapture

  @no_integration_error "No video integration configured. " <>
                          "Please add a video integration in the dashboard."

  describe "create_meeting_room/1" do
    test "returns error when user_id is nil" do
      assert {:error, :user_id_required} = Rooms.create_meeting_room(nil)
    end

    test "returns error when user has no video integration" do
      user = insert(:user)

      assert {:error, message} = Rooms.create_meeting_room(user.id)
      assert String.contains?(message, "No video integration configured")
    end

    test "successfully creates room using specific integration" do
      user = insert(:user)

      {:ok, integration} =
        VideoIntegrationQueries.create(%{
          user_id: user.id,
          name: "MiroTalk",
          provider: "mirotalk",
          base_url: "https://mirotalk.test",
          api_key: "test-key"
        })

      # One MiroTalk API call: booking a room no longer pays for a pre-flight
      # connection test inside `validate_config/1` on top of the real request.
      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok,
         %Req.Response{
           status: 200,
           body: Jason.encode!(%{"meeting" => "https://mirotalk.test/room123"})
         }}
      end)

      assert {:ok, context} = Rooms.create_meeting_room(user.id, integration_id: integration.id)
      assert context.provider_type == :mirotalk
      assert context.room_data.room_id == "https://mirotalk.test/room123"
    end

    test "refreshes token for Google Meet if needed during room creation" do
      user = insert(:user)

      {:ok, integration} =
        VideoIntegrationQueries.create(%{
          user_id: user.id,
          name: "Google Meet",
          provider: "google_meet",
          access_token: "expired",
          refresh_token: "refresh",
          token_expires_at: DateTime.add(DateTime.utc_now(), -3600)
        })

      # Mock token refresh
      expect(Tymeslot.GoogleOAuthHelperMock, :refresh_access_token, fn "refresh", _scope, _opts ->
        {:ok,
         %{
           access_token: "new_token",
           refresh_token: "new_refresh",
           expires_at: DateTime.add(DateTime.utc_now(), 3600),
           scope: "scope"
         }}
      end)

      # Mock Google Meet REST API call (space creation)
      expect(Tymeslot.HTTPClientMock, :request, fn :post, _url, _body, _headers, _opts ->
        {:ok,
         %Req.Response{
           status: 200,
           body:
             Jason.encode!(%{
               "name" => "spaces/NgPxrxVDQF8B",
               "meetingUri" => "https://meet.google.com/abc-defg-hij",
               "meetingCode" => "abc-defg-hij"
             })
         }}
      end)

      assert {:ok, context} = Rooms.create_meeting_room(user.id, integration_id: integration.id)
      assert context.provider_type == :google_meet
      assert context.room_data.room_id == "NgPxrxVDQF8B"
      assert context.room_data.meeting_url == "https://meet.google.com/abc-defg-hij"

      # Verify token was updated in DB
      updated = Repo.get(VideoIntegrationSchema, integration.id)
      decrypted = VideoIntegrationSchema.decrypt_credentials(updated)
      assert decrypted.access_token == "new_token"
    end

    test "successfully creates room via Zoom provider" do
      user = insert(:user)

      integration = zoom_integration(user)

      expect(Tymeslot.ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

      expect(Tymeslot.HTTPClientMock, :request, 2, fn
        :post, _url, _body, _headers, _opts ->
          {:ok,
           %Req.Response{
             status: 201,
             body:
               Jason.encode!(%{
                 "id" => 987_654_321,
                 "join_url" => "https://zoom.us/j/987654321",
                 "start_url" => "https://zoom.us/s/987654321?zak=xyz",
                 "password" => "s3cr3t",
                 "host_email" => "host@example.com"
               })
           }}

        :get, url, _body, _headers, _opts ->
          assert url == "https://api.zoom.us/v2/meetings/987654321"

          {:ok,
           %Req.Response{
             status: 200,
             body: Jason.encode!(%{"id" => 987_654_321, "status" => "waiting"})
           }}
      end)

      assert {:ok, context} = Rooms.create_meeting_room(user.id, integration_id: integration.id)
      assert context.provider_type == :zoom
      assert context.room_data.meeting_url =~ "zoom.us"
    end

    test "refreshes token for Zoom if needed during room creation and persists to database" do
      user = insert(:user)

      integration =
        zoom_integration(user, %{
          access_token: "expired_token",
          token_expires_at: DateTime.add(DateTime.utc_now(), -3600)
        })

      expect(Tymeslot.ZoomOAuthHelperMock, :validate_token, fn _config ->
        {:ok, :needs_refresh}
      end)

      expect(Tymeslot.ZoomOAuthHelperMock, :refresh_access_token, fn "refresh_token",
                                                                     nil,
                                                                     _opts ->
        {:ok,
         %{
           access_token: "new_zoom_token",
           refresh_token: "new_refresh_token",
           expires_at: DateTime.add(DateTime.utc_now(), 3600),
           scope: "meeting:write:meeting"
         }}
      end)

      expect(Tymeslot.HTTPClientMock, :request, 2, fn
        :post, _url, _body, _headers, _opts ->
          {:ok,
           %Req.Response{
             status: 201,
             body:
               Jason.encode!(%{
                 "id" => 111_222_333,
                 "join_url" => "https://zoom.us/j/111222333",
                 "start_url" => "https://zoom.us/s/111222333?zak=abc",
                 "password" => nil,
                 "host_email" => nil
               })
           }}

        :get, _url, _body, _headers, _opts ->
          {:ok,
           %Req.Response{
             status: 200,
             body: Jason.encode!(%{"id" => 111_222_333, "status" => "waiting"})
           }}
      end)

      assert {:ok, context} = Rooms.create_meeting_room(user.id, integration_id: integration.id)
      assert context.provider_type == :zoom
      assert context.room_data.meeting_url =~ "zoom.us"

      # Verify token was persisted to the database
      updated = Repo.get(VideoIntegrationSchema, integration.id)
      decrypted = VideoIntegrationSchema.decrypt_credentials(updated)
      assert decrypted.access_token == "new_zoom_token"
    end

    test "handles concurrent room creation and token refresh gracefully" do
      # Note: This is a complex test because Mox expectations are per-process by default.
      # We need to use allow/2 to share expectations between processes if we want to test concurrency properly.
      # For now, we simulate concurrent calls and ensure they both finish without crashing.
      user = insert(:user)

      {:ok, integration} =
        VideoIntegrationQueries.create(%{
          user_id: user.id,
          name: "Google Meet Concurrent",
          provider: "google_meet",
          access_token: "expired",
          refresh_token: "refresh",
          token_expires_at: DateTime.add(DateTime.utc_now(), -3600)
        })

      # Allow the mock helper to be called from other processes
      stub(Tymeslot.GoogleOAuthHelperMock, :refresh_access_token, fn _token, _scope, _opts ->
        {:ok,
         %{
           access_token: "new_token_#{System.unique_integer()}",
           refresh_token: "refresh",
           expires_at: DateTime.add(DateTime.utc_now(), 3600),
           scope: "scope"
         }}
      end)

      stub(Tymeslot.HTTPClientMock, :request, fn _method, _url, _body, _headers, _opts ->
        {:ok,
         %Req.Response{
           status: 200,
           body:
             Jason.encode!(%{
               "name" => "spaces/NgPxrxVDQF8B",
               "meetingUri" => "https://meet.google.com/abc-defg-hij",
               "meetingCode" => "abc-defg-hij"
             })
         }}
      end)

      # Start two concurrent requests
      t1 =
        Task.async(fn ->
          Rooms.create_meeting_room(user.id, integration_id: integration.id)
        end)

      t2 =
        Task.async(fn ->
          Rooms.create_meeting_room(user.id, integration_id: integration.id)
        end)

      # Both must finish: a task still running is a failure, not a skip.
      for result <- Task.await_many([t1, t2], 30_000) do
        assert {:ok, room} = result
        assert room.provider_type == :google_meet
      end

      # Integration should have some version of the new tokens
      updated = Repo.get(VideoIntegrationSchema, integration.id)
      decrypted = VideoIntegrationSchema.decrypt_credentials(updated)
      assert decrypted.access_token =~ "new_token_"
    end
  end

  describe "create_join_url/5" do
    test "returns invalid_parameters when the room data carries no provider config" do
      meeting_context = %MeetingContext{
        provider_type: :mirotalk,
        provider_module: MiroTalkProvider,
        room_data: %RoomData{
          room_id: "room123",
          meeting_url: "https://mirotalk.example.com/room123",
          provider_data: %{},
          provider_config: nil
        }
      }

      participant_name = "John Doe"
      participant_email = "john@example.com"
      role = "attendee"
      meeting_time = DateTime.utc_now()

      # MiroTalk's create_join_url/5 needs a :provider_config in the room data
      # to build a token-bearing URL, and this context has none.
      result =
        Rooms.create_join_url(
          meeting_context,
          participant_name,
          participant_email,
          role,
          meeting_time
        )

      assert {:error, :invalid_parameters} = result
    end

    # The adapter times each room operation once, under the video prefix; the
    # layer above it used to time it again under the calendar's.
    test "emits one video telemetry event per join URL" do
      parent = self()
      handler_id = "rooms-join-url-#{System.unique_integer([:positive])}"

      :telemetry.attach_many(
        handler_id,
        [[:tymeslot, :video, :create_join_url], [:tymeslot, :calendar, :video_create_join_url]],
        fn event, _measurements, metadata, _config -> send(parent, {:timed, event, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      meeting_context = %MeetingContext{
        provider_type: :mirotalk,
        provider_module: MiroTalkProvider,
        room_data: %RoomData{
          room_id: "room123",
          meeting_url: "https://mirotalk.example.com/room123",
          provider_data: %{},
          provider_config: nil
        }
      }

      Rooms.create_join_url(meeting_context, "John Doe", "john@example.com", "attendee", nil)

      assert_received {:timed, [:tymeslot, :video, :create_join_url],
                       %{provider: :mirotalk, status: :error}}

      refute_received {:timed, _event, _metadata}
    end

    test "logs the role and room fingerprint but never the participant's name" do
      meeting_context = %MeetingContext{
        provider_type: :mirotalk,
        provider_module: MiroTalkProvider,
        room_data: %RoomData{
          room_id: "https://mirotalk.example.com/room123",
          meeting_url: "https://mirotalk.example.com/room123",
          provider_data: %{},
          provider_config: %{base_url: "https://mirotalk.example.com", api_key: "test-key"}
        }
      }

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok,
         %Req.Response{
           status: 200,
           body: Jason.encode!(%{"join" => "https://mirotalk.example.com/join/room123"})
         }}
      end)

      logged =
        capture_lifecycle(fn ->
          assert {:ok, _join_url} =
                   Rooms.create_join_url(
                     meeting_context,
                     "Jonquil Featherstone",
                     "jonquil@example.com",
                     "participant",
                     DateTime.utc_now()
                   )
        end)

      # Anchor first: without these the refutes below would pass just as happily
      # on an empty capture.
      assert logged =~ "Creating join URL for participant"
      assert logged =~ "Successfully created join URL"
      assert logged =~ "role: \"participant\""
      # b0e92c16 is the first eight hex characters of the SHA-256 of
      # "https://mirotalk.example.com/room123", pinned rather than recomputed so
      # the assertion cannot move with the code it checks.
      assert logged =~ "room_ref: \"b0e92c16\""

      refute logged =~ "Jonquil"
      refute logged =~ "Featherstone"
      refute logged =~ "jonquil@example.com"
      refute logged =~ "room123"
    end
  end

  # A room id is a join credential for every link-based provider: MiroTalk's is
  # the meeting URL itself, so a log sink holding one hands whoever can read it
  # a way into the call. The rule is provider-wide rather than per-provider,
  # because the next link-based provider added here would be the one to forget
  # it. `room_ref`, a fingerprint, is what correlates the lines instead.
  describe "room ids in logs" do
    test "creating a room logs a fingerprint, never the room id" do
      user = insert(:user)

      {:ok, integration} =
        VideoIntegrationQueries.create(%{
          user_id: user.id,
          name: "MiroTalk",
          provider: "mirotalk",
          base_url: "https://mirotalk.test",
          api_key: "test-key"
        })

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok,
         %Req.Response{
           status: 200,
           body: Jason.encode!(%{"meeting" => "https://mirotalk.test/room123"})
         }}
      end)

      logged =
        capture_lifecycle(fn ->
          assert {:ok, context} =
                   Rooms.create_meeting_room(user.id, integration_id: integration.id)

          # The id the provider handed back really is the join link, which is
          # what makes logging it a leak rather than a nuisance.
          assert context.room_data.room_id == "https://mirotalk.test/room123"
        end)

      assert logged =~ "Successfully created meeting room"
      # 86bdd902 is the first eight hex characters of the SHA-256 of
      # "https://mirotalk.test/room123".
      assert logged =~ "room_ref: \"86bdd902\""
      refute logged =~ "room123"
    end

    test "updating a room logs a fingerprint, never the room id" do
      user = insert(:user)
      integration = zoom_integration(user)

      expect(Tymeslot.ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

      expect(Tymeslot.HTTPClientMock, :request, fn :patch, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 204, body: ""}}
      end)

      logged =
        capture_lifecycle(fn ->
          assert :ok =
                   Rooms.update_meeting_room(user.id,
                     integration_id: integration.id,
                     room_id: "987654321",
                     topic: "Rescheduled Meeting"
                   )
        end)

      assert logged =~ "Updating meeting room"
      # 8a9bcf1e is the first eight hex characters of the SHA-256 of "987654321".
      assert logged =~ "room_ref: \"8a9bcf1e\""
      refute logged =~ "987654321"
    end

    test "deleting a room logs a fingerprint, never the room id" do
      user = insert(:user)
      integration = zoom_integration(user)

      expect(Tymeslot.ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

      expect(Tymeslot.HTTPClientMock, :request, fn :delete, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 204, body: ""}}
      end)

      logged =
        capture_lifecycle(fn ->
          assert :ok =
                   Rooms.delete_meeting_room(user.id,
                     integration_id: integration.id,
                     room_id: "987654321"
                   )
        end)

      assert logged =~ "Deleting meeting room"
      assert logged =~ "room_ref: \"8a9bcf1e\""
      refute logged =~ "987654321"
    end
  end

  describe "update_meeting_room/2" do
    test "returns error when room_id opt is missing" do
      user = insert(:user)

      # No HTTP call expected — fetch_required_opt short-circuits before any
      # provider dispatch.
      assert {:error, {:missing_required_opt, :room_id}} =
               Rooms.update_meeting_room(user.id, [])
    end

    test "returns error when user has no matching video integration" do
      user = insert(:user)

      # No integration_id in opts → get_provider_config returns not-found error.
      assert {:error, message} =
               Rooms.update_meeting_room(user.id, room_id: "123456789")

      assert message == @no_integration_error
    end

    test "dispatches PATCH to Zoom and returns :ok on success" do
      user = insert(:user)

      integration = zoom_integration(user)

      expect(Tymeslot.ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

      expect(Tymeslot.HTTPClientMock, :request, fn :patch, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 204, body: ""}}
      end)

      assert :ok =
               Rooms.update_meeting_room(user.id,
                 integration_id: integration.id,
                 room_id: "987654321",
                 topic: "Rescheduled Meeting"
               )
    end
  end

  describe "delete_meeting_room/2" do
    test "returns error when room_id opt is missing" do
      user = insert(:user)

      assert {:error, {:missing_required_opt, :room_id}} =
               Rooms.delete_meeting_room(user.id, [])
    end

    test "returns error when user has no matching video integration" do
      user = insert(:user)

      assert {:error, message} =
               Rooms.delete_meeting_room(user.id, room_id: "123456789")

      assert message == @no_integration_error
    end

    test "dispatches DELETE to Zoom and returns :ok on success" do
      user = insert(:user)

      integration = zoom_integration(user)

      expect(Tymeslot.ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

      expect(Tymeslot.HTTPClientMock, :request, fn :delete, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 204, body: ""}}
      end)

      assert :ok =
               Rooms.delete_meeting_room(user.id,
                 integration_id: integration.id,
                 room_id: "987654321"
               )
    end

    test "returns :ok without an HTTP call for a provider that lacks delete_meeting_room" do
      user = insert(:user)

      # MiroTalk does not implement delete_meeting_room/2, so the
      # callback_exported? guard in ProviderAdapter returns :ok without any
      # network call. No mock expectation is registered — verify_on_exit! will
      # fail the test if an unexpected call is made.
      {:ok, integration} =
        VideoIntegrationQueries.create(%{
          user_id: user.id,
          name: "MiroTalk",
          provider: "mirotalk",
          base_url: "https://mirotalk.test",
          api_key: "test-key"
        })

      assert :ok =
               Rooms.delete_meeting_room(user.id,
                 integration_id: integration.id,
                 room_id: "some-room-id"
               )
    end
  end

  # The lifecycle lines are `info` and `debug`, both below the level
  # `config/test.exs` pins, hence the override. It is global, which is one of
  # the reasons this module is `async: false`. `dump/1` renders the metadata the
  # console formatter would drop, so a `refute` here covers the whole record.
  defp capture_lifecycle(fun) do
    events =
      LogCapture.with_capture([logger_level: :debug], fn ->
        fun.()
        LogCapture.drain()
      end)

    Enum.map_join(events, "\n", &LogCapture.dump/1)
  end

  defp zoom_integration(user, overrides \\ %{}) do
    defaults = %{
      user_id: user.id,
      name: "Zoom",
      provider: "zoom",
      access_token: "valid_token",
      refresh_token: "refresh_token",
      token_expires_at: DateTime.add(DateTime.utc_now(), 3600),
      oauth_scope: "meeting:write:meeting meeting:update:meeting meeting:delete:meeting"
    }

    {:ok, integration} = VideoIntegrationQueries.create(Map.merge(defaults, overrides))
    integration
  end
end
