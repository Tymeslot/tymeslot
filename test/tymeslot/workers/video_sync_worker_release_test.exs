defmodule Tymeslot.Workers.VideoSyncWorkerReleaseTest do
  @moduledoc """
  Drives the video-room sync worker's `"release"` action: deleting a provider
  room that a rescheduled meeting let go of when it moved to another video
  integration. The job carries the room's identity in its own args, because
  the meeting no longer points at the room by the time it runs.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo
  @moduletag :workers

  import Mox
  import Tymeslot.MeetingTestHelpers
  import Tymeslot.WorkerTestHelpers, only: [persisted_job: 2, persisted_job: 3]

  alias Tymeslot.CalendarGrid.EventVideoRoomSchema
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Repo
  alias Tymeslot.TeamsOAuthHelperMock
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Workers.VideoSyncWorker
  alias Tymeslot.ZoomOAuthHelperMock

  setup :verify_on_exit!

  describe "perform/1 — release" do
    test "DELETEs the room from the args and leaves the meeting alone" do
      %{user: user} = create_user_with_profile()
      integration = insert(:zoom_video_integration, user: user)

      # The meeting has since moved on to a room of its own; the release must
      # not touch it.
      meeting =
        insert_meeting_for_user(user, %{
          video_integration_id: integration.id,
          video_provider: "zoom",
          video_room_id: "new-room"
        })

      stub(ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

      expect(HTTPClientMock, :request, fn :delete, url, _body, _headers, _opts ->
        assert url == "https://api.zoom.us/v2/meetings/old-room"
        {:ok, %Req.Response{status: 204, body: ""}}
      end)

      assert :ok = perform_job(VideoSyncWorker, release_args(meeting, integration.id, "old-room"))
      assert Repo.reload!(meeting).video_room_id == "new-room"
    end

    test "falls back to the user's current integration when the recorded one is gone" do
      %{user: user} = create_user_with_profile()
      meeting = insert_meeting_for_user(user)
      insert(:zoom_video_integration, user: user)

      stub(ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

      expect(HTTPClientMock, :request, fn :delete, url, _body, _headers, _opts ->
        assert url == "https://api.zoom.us/v2/meetings/old-room"
        {:ok, %Req.Response{status: 204, body: ""}}
      end)

      # An id no integration row carries any more, as after a disconnect.
      assert :ok = perform_job(VideoSyncWorker, release_args(meeting, 987_654_321, "old-room"))
    end

    test "waits for a reconnect instead of discarding an unreachable room" do
      %{user: user} = create_user_with_profile()
      meeting = insert_meeting_for_user(user)

      job = persisted_job(VideoSyncWorker, release_args(meeting, nil, "old-room"))

      assert {:snooze, 86_400} = VideoSyncWorker.perform(job)
    end

    test "waits for a reconnect when the provider refuses the sign-in" do
      %{user: user} = create_user_with_profile()
      integration = insert(:zoom_video_integration, user: user)
      meeting = insert_meeting_for_user(user)
      zoom_refuses_grant()

      # Snoozes spent on an outage beforehand leave the wait whole.
      job =
        persisted_job(VideoSyncWorker, release_args(meeting, integration.id, "old-room"),
          meta: %{"snoozed" => 13}
        )

      assert {:snooze, 86_400} = VideoSyncWorker.perform(job)
      assert Repo.reload!(integration).needs_reauth

      # Reconnected in the meantime: the next run deletes the room.
      expect(ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

      expect(HTTPClientMock, :request, fn :delete, url, _body, _headers, _opts ->
        assert url == "https://api.zoom.us/v2/meetings/old-room"
        {:ok, %Req.Response{status: 204, body: ""}}
      end)

      assert :ok = job |> Repo.reload!() |> VideoSyncWorker.perform()
    end

    test "waits for a reconnect when the grant lacks the delete scope" do
      %{user: user} = create_user_with_profile()

      integration =
        insert(:zoom_video_integration, user: user, oauth_scope: "meeting:write:meeting")

      meeting = insert_meeting_for_user(user)
      job = persisted_job(VideoSyncWorker, release_args(meeting, integration.id, "old-room"))

      assert {:snooze, 86_400} = VideoSyncWorker.perform(job)
      assert Repo.reload!(integration).needs_reauth
    end

    test "waits for a reconnect when Graph refuses the token of a Teams room" do
      %{user: user} = create_user_with_profile()
      integration = teams_integration(user)
      meeting = insert_meeting_for_user(user)

      stub(TeamsOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

      expect(HTTPClientMock, :request, fn :delete, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 401, body: ""}}
      end)

      args = %{
        release_args(meeting, integration.id, "old-event")
        | "video_provider" => "teams"
      }

      assert {:snooze, 86_400} = VideoSyncWorker.perform(persisted_job(VideoSyncWorker, args))
      assert Repo.reload!(integration).needs_reauth
    end

    test "gives up loudly once the wait is spent" do
      %{user: user} = create_user_with_profile()
      meeting = insert_meeting_for_user(user)

      events =
        LogCapture.with_capture([scope: :test], fn ->
          job =
            persisted_job(VideoSyncWorker, release_args(meeting, nil, "old-room"),
              meta: %{"snoozed" => 14, "day_waits" => 14}
            )

          assert {:discard, "No video integration can reach the provider room"} =
                   VideoSyncWorker.perform(job)

          LogCapture.drain()
        end)

      logged = Enum.map_join(events, "\n", &LogCapture.dump/1)

      assert logged =~ "Giving up on a provider video room nothing could reach"
      assert logged =~ "action: \"release\""
      assert logged =~ "meeting_id: \"#{meeting.id}\""
      refute logged =~ "old-room"
    end
  end

  # Nothing else would touch these rooms once the integration is reconnected.
  describe "perform/1, other rooms only the job knows of" do
    setup do
      %{user: user} = create_user_with_profile()
      zoom_refuses_grant()
      %{user: user, integration: insert(:zoom_video_integration, user: user)}
    end

    test "waits to delete a room by its provider id", %{user: user, integration: integration} do
      job =
        persisted_job(VideoSyncWorker, %{
          "user_id" => user.id,
          "video_integration_id" => integration.id,
          "room_id" => "777",
          "action" => "delete"
        })

      assert {:snooze, 86_400} = VideoSyncWorker.perform(job)
    end

    for action <- ["update", "delete"] do
      test "waits to #{action} the room of a calendar event", ctx do
        room = insert_event_room(ctx.user, ctx.integration)

        job =
          persisted_job(VideoSyncWorker, %{
            "event_room_id" => room.id,
            "action" => unquote(action)
          })

        assert {:snooze, 86_400} = VideoSyncWorker.perform(job)
        assert Repo.reload!(room)
      end
    end
  end

  defp insert_event_room(user, integration) do
    starts_at = DateTime.add(DateTime.utc_now(:second), 86_400)

    Repo.insert!(%EventVideoRoomSchema{
      user_id: user.id,
      video_integration_id: integration.id,
      provider: "zoom",
      event_uid: "grid-event-1",
      room_id: "555",
      lobby_opens_at: starts_at,
      ends_at: DateTime.add(starts_at, 3600)
    })
  end

  defp teams_integration(user),
    do:
      insert(:video_integration,
        user: user,
        provider: "teams",
        oauth_scope: "Calendars.ReadWrite",
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
      )

  defp zoom_refuses_grant do
    expect(ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

    expect(HTTPClientMock, :request, fn _verb, _url, _body, _headers, _opts ->
      {:ok, %Req.Response{status: 401, body: ~s({"code":124,"message":"Invalid access token"})}}
    end)

    expect(ZoomOAuthHelperMock, :refresh_access_token, fn _refresh, _scope, _opts ->
      {:error, "Token refresh failed: invalid_grant"}
    end)
  end

  defp release_args(meeting, integration_id, room_id) do
    %{
      "action" => "release",
      "meeting_id" => meeting.id,
      "room_id" => room_id,
      "video_provider" => "zoom",
      "video_integration_id" => integration_id,
      "organizer_user_id" => meeting.organizer_user_id
    }
  end
end
