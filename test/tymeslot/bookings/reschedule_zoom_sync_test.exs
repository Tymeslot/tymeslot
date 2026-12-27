defmodule Tymeslot.Bookings.RescheduleZoomSyncTest do
  @moduledoc """
  Zoom video-room sync coverage for `Tymeslot.Bookings.Reschedule.execute/4`,
  split out of `reschedule_test.exs` to keep that module under the line-count
  limit.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo
  @moduletag :bookings

  import Mox

  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Video
  alias Tymeslot.Meetings.VideoRooms
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.VideoSyncWorker
  alias Tymeslot.ZoomOAuthHelperMock
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.MeetingTestHelpers

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()
    # The reschedule submit re-reads the host's connected calendars
    # (`Tymeslot.Bookings.CalendarCheck`); these tests are about a host with
    # nothing else in their diary.
    TestMocks.stub_no_calendar_events()
    :ok
  end

  # A grant without the delete scope; the factory's Zoom holds all three.
  @zoom_scope "meeting:write:meeting meeting:update:meeting"

  describe "Zoom video room sync" do
    test "still enqueues the update job after the integration was disconnected" do
      %{user: user, profile: _profile} = create_always_bookable_profile()
      integration = insert(:zoom_video_integration, user: user, oauth_scope: @zoom_scope)

      meeting =
        insert_meeting_for_user(user, %{
          video_integration_id: integration.id,
          video_provider: "zoom",
          video_room_id: "123456789",
          title: "Customer call"
        })

      assert {:ok, :deleted} = Video.delete_integration(user.id, integration.id)

      new_params = %{
        date: Date.to_string(Date.add(Date.utc_today(), 2)),
        time: "2:00 PM",
        duration: "60min",
        user_timezone: "America/New_York"
      }

      assert {:ok, updated} =
               Reschedule.execute(meeting.uid, new_params, meeting.organizer_user_id)

      assert updated.video_integration_id == nil

      # Otherwise the Zoom meeting keeps advertising the old time on a join URL
      # the attendee still holds.
      assert_enqueued(
        worker: VideoSyncWorker,
        args: %{"meeting_id" => updated.id, "action" => "update"}
      )
    end

    test "enqueues a video-sync update job that PATCHes the Zoom meeting with new times" do
      %{user: user, profile: _profile} = create_always_bookable_profile()
      integration = insert(:zoom_video_integration, user: user, oauth_scope: @zoom_scope)

      meeting =
        insert_meeting_for_user(user, %{
          video_integration_id: integration.id,
          video_room_id: "123456789",
          title: "Intro call",
          summary: "Customer call"
        })

      new_params = %{
        date: Date.to_string(Date.add(Date.utc_today(), 2)),
        time: "2:00 PM",
        duration: "60min",
        user_timezone: "America/New_York"
      }

      assert {:ok, updated} =
               Reschedule.execute(meeting.uid, new_params, meeting.organizer_user_id)

      # The provider PATCH is deferred to a supervised, retrying Oban job — not
      # made inline — so a transient Zoom failure no longer permanently
      # desyncs the meeting's scheduled time.
      assert_enqueued(
        worker: VideoSyncWorker,
        args: %{"meeting_id" => updated.id, "action" => "update"}
      )

      stub(ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

      expect(HTTPClientMock, :request, fn :patch, url, body, headers, _opts ->
        assert url == "https://api.zoom.us/v2/meetings/123456789"
        assert {"Authorization", "Bearer access-token"} in headers

        decoded = Jason.decode!(body)
        # The summary, not the title: the topic the meeting was created with.
        assert decoded["topic"] == "Customer call"
        # The job re-reads the meeting, so the PATCH carries the *new* duration.
        assert decoded["duration"] == 60
        assert decoded["start_time"] == DateTime.to_iso8601(updated.start_time)

        {:ok, %Req.Response{status: 204, body: ""}}
      end)

      assert :ok =
               perform_job(VideoSyncWorker, %{"meeting_id" => updated.id, "action" => "update"})
    end

    # The booking has no room yet as it moves, so the reschedule has nothing to
    # move at Zoom, and the room arrives set to the old time.
    test "moves the Zoom meeting of a booking rescheduled while it was being created" do
      %{user: user} = create_always_bookable_profile()
      integration = insert(:zoom_video_integration, user: user, oauth_scope: @zoom_scope)
      meeting = insert_meeting_for_user(user, %{video_integration_id: integration.id})
      old_start = meeting.start_time

      new_params = %{
        date: Date.to_string(Date.add(Date.utc_today(), 2)),
        time: "2:00 PM",
        duration: "60min",
        user_timezone: "America/New_York"
      }

      stub(ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

      expect_zoom_create(fn body ->
        assert body["start_time"] == DateTime.to_iso8601(old_start)

        assert {:ok, _moved} =
                 Reschedule.execute(meeting.uid, new_params, meeting.organizer_user_id)

        refute_enqueued(worker: VideoSyncWorker)
      end)

      assert {:ok, attached} = VideoRooms.add_video_room_to_meeting(meeting.id)
      assert attached.video_room_id == "777"
      refute DateTime.compare(attached.start_time, old_start) == :eq
      assert attached.video_room_expires_at == DateTime.add(attached.end_time, 1800)

      args = %{"meeting_id" => meeting.id, "action" => "update"}
      assert_enqueued(worker: VideoSyncWorker, args: args)

      expect(HTTPClientMock, :request, fn :patch, url, body, _headers, _opts ->
        assert url =~ "/meetings/777"
        assert Jason.decode!(body)["start_time"] == DateTime.to_iso8601(attached.start_time)
        {:ok, %Req.Response{status: 204, body: ""}}
      end)

      assert :ok = perform_job(VideoSyncWorker, args)
    end

    test "sends Zoom nothing more for a booking that stayed where it was" do
      %{user: user} = create_always_bookable_profile()
      integration = insert(:zoom_video_integration, user: user, oauth_scope: @zoom_scope)
      meeting = insert_meeting_for_user(user, %{video_integration_id: integration.id})
      stub(ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

      expect_zoom_create(fn _body -> :ok end)

      assert {:ok, attached} = VideoRooms.add_video_room_to_meeting(meeting.id)
      assert attached.video_room_expires_at == DateTime.add(attached.end_time, 1800)
      refute_enqueued(worker: VideoSyncWorker)
    end

    test "still reschedules successfully and the job retries when Zoom update fails" do
      %{user: user, profile: _profile} = create_always_bookable_profile()
      integration = insert(:zoom_video_integration, user: user, oauth_scope: @zoom_scope)

      meeting =
        insert_meeting_for_user(user, %{
          video_integration_id: integration.id,
          video_room_id: "777"
        })

      new_params = %{
        date: Date.to_string(Date.add(Date.utc_today(), 2)),
        time: "2:00 PM",
        duration: "60min",
        user_timezone: "America/New_York"
      }

      assert {:ok, updated} =
               Reschedule.execute(meeting.uid, new_params, meeting.organizer_user_id)

      assert_enqueued(
        worker: VideoSyncWorker,
        args: %{"meeting_id" => updated.id, "action" => "update"}
      )

      # A transient Zoom failure surfaces as {:error, _} from the job so Oban
      # retries it.
      stub(ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

      expect(HTTPClientMock, :request, fn :patch, _url, _body, _headers, _opts ->
        {:error, :timeout}
      end)

      assert {:error, _reason} =
               perform_job(VideoSyncWorker, %{"meeting_id" => updated.id, "action" => "update"})
    end

    test "asks the host to reconnect when Zoom no longer accepts their sign-in" do
      %{user: user, profile: _profile} = create_always_bookable_profile()
      integration = insert(:zoom_video_integration, user: user, oauth_scope: @zoom_scope)

      meeting =
        insert_meeting_for_user(user, %{
          video_integration_id: integration.id,
          video_room_id: "888"
        })

      new_params = %{
        date: Date.to_string(Date.add(Date.utc_today(), 2)),
        time: "2:00 PM",
        duration: "60min",
        user_timezone: "America/New_York"
      }

      assert {:ok, updated} =
               Reschedule.execute(meeting.uid, new_params, meeting.organizer_user_id)

      stub(ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

      expect(HTTPClientMock, :request, fn :patch, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 401, body: ~s({"code":124,"message":"Invalid access token"})}}
      end)

      expect(ZoomOAuthHelperMock, :refresh_access_token, fn _refresh, _scope, _opts ->
        {:error, "Token refresh failed: invalid_grant"}
      end)

      # Not retried: reconnecting queues the update again.
      assert {:discard, _reason} =
               perform_job(VideoSyncWorker, %{"meeting_id" => updated.id, "action" => "update"})

      assert Repo.reload!(integration).needs_reauth

      assert_enqueued(
        worker: EmailWorker,
        args: %{
          "action" => "send_integration_reauth_notification",
          "integration_id" => integration.id
        }
      )
    end

    test "does not enqueue a video-sync job when meeting has no video_room_id" do
      %{user: user, profile: _profile} = create_always_bookable_profile()
      integration = insert(:zoom_video_integration, user: user, oauth_scope: @zoom_scope)

      meeting =
        insert_meeting_for_user(user, %{
          video_integration_id: integration.id,
          video_room_id: nil
        })

      new_params = %{
        date: Date.to_string(Date.add(Date.utc_today(), 2)),
        time: "2:00 PM",
        duration: "60min",
        user_timezone: "America/New_York"
      }

      assert {:ok, _updated} =
               Reschedule.execute(meeting.uid, new_params, meeting.organizer_user_id)

      refute_enqueued(worker: VideoSyncWorker)
    end
  end

  # Zoom creates meeting 777, running `meanwhile` on the request body before it
  # answers, and then reads it back to Tymeslot.
  defp expect_zoom_create(meanwhile) do
    expect(HTTPClientMock, :request, 2, fn
      :post, _url, body, _headers, _opts ->
        meanwhile.(Jason.decode!(body))

        {:ok,
         %Req.Response{
           status: 201,
           body: Jason.encode!(%{"id" => 777, "join_url" => "https://zoom.us/j/777"})
         }}

      :get, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 200, body: Jason.encode!(%{"id" => 777})}}
    end)
  end
end
