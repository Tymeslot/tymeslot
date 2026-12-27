defmodule Tymeslot.Workers.VideoRoomWorkerTest do
  use Tymeslot.DataCase, async: false

  @moduletag :workers
  @moduletag sync: :logger

  use Oban.Testing, repo: Tymeslot.Repo
  import Mox
  import Tymeslot.Factory
  import Tymeslot.WorkerTestHelpers
  import Tymeslot.Test.ChannelFanoutJobs, only: [run_channel_fanout: 0]

  alias Ecto.Changeset
  alias Ecto.UUID
  alias ExUnit.CaptureLog
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Webhooks
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.VideoRoomWorker
  alias Tymeslot.Workers.WebhookWorker
  alias Tymeslot.ZoomOAuthHelperMock

  setup :verify_on_exit!

  describe "perform/1 - input validation" do
    test "handles missing meeting_id" do
      assert_raise FunctionClauseError, fn ->
        perform_job(VideoRoomWorker, %{})
      end
    end

    test "handles invalid meeting_id type" do
      user = insert(:user)
      insert(:video_integration, user: user, provider: "mirotalk")

      # String meeting_id should be converted to string internally
      result = perform_job(VideoRoomWorker, %{"meeting_id" => "invalid-id"})

      # Should discard job (meeting not found)
      assert {:discard, "Meeting not found"} = result
    end

    test "handles non-existent meeting" do
      # Use a valid UUID format that doesn't exist in database
      non_existent_uuid = UUID.generate()

      result = perform_job(VideoRoomWorker, %{"meeting_id" => non_existent_uuid})

      # Worker discards jobs for non-existent meetings (no point retrying)
      assert {:discard, "Meeting not found"} = result
    end

    test "discards when video integration is missing and sends fallback emails" do
      user = insert(:user)
      _profile = insert(:profile, user: user)

      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          organizer_email: user.email,
          video_integration_id: nil
        )

      result =
        perform_job(
          VideoRoomWorker,
          %{"meeting_id" => meeting.id, "announce" => true},
          attempt: 1
        )

      assert {:discard, "Video integration missing"} = result
      assert_enqueued(worker: EmailWorker)
    end

    test "discards on the first attempt when the account cannot host video meetings" do
      user = insert(:user)
      _profile = insert(:profile, user: user)

      integration =
        insert(:video_integration,
          user: user,
          provider: "teams",
          oauth_scope: "Calendars.ReadWrite",
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        )

      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          organizer_email: user.email,
          video_integration_id: integration.id
        )

      stub(Tymeslot.TeamsOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)
      # No booking calendar: the Teams meeting needs an event of its own.
      stub(Tymeslot.CalendarMock, :get_booking_integration_info, fn _meeting ->
        {:error, :no_integration}
      end)

      # Graph creates the calendar event but returns no Teams link: the account
      # has no Teams licence. That never changes on a retry.
      stub(Tymeslot.HTTPClientMock, :request, fn
        :post, _url, _body, _headers, _opts ->
          {:ok, %Req.Response{status: 201, body: Jason.encode!(%{"id" => "orphan-1"})}}

        :delete, _url, _body, _headers, _opts ->
          {:ok, %Req.Response{status: 204, body: ""}}
      end)

      # Ten attempts against this used to end in a permanent-failure alert, and
      # the daily recovery scan re-queued it to fail again the next day.
      assert {:discard, "Account cannot host video meetings"} =
               perform_job(
                 VideoRoomWorker,
                 %{"meeting_id" => meeting.id, "announce" => true},
                 attempt: 1
               )

      # Giving up must not cost the attendees their booking: it is announced
      # now, without a link, rather than after the attempts are spent.
      assert_enqueued(worker: EmailWorker)
    end

    test "discards and still announces when the integration is missing required permissions" do
      user = insert(:user)
      _profile = insert(:profile, user: user)

      # No Calendars.ReadWrite consent: the provider reports this as
      # `:insufficient_scope` before touching Graph, and only reconnecting
      # the integration can change it, which its owner is asked for.
      integration =
        insert(:video_integration,
          user: user,
          provider: "teams",
          oauth_scope: "",
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        )

      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          organizer_email: user.email,
          video_integration_id: integration.id
        )

      stub(Tymeslot.TeamsOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)
      # No booking calendar: the Teams meeting needs an event of its own.
      stub(Tymeslot.CalendarMock, :get_booking_integration_info, fn _meeting ->
        {:error, :no_integration}
      end)

      assert {:discard, "Video integration lacks a required permission"} =
               perform_job(
                 VideoRoomWorker,
                 %{"meeting_id" => meeting.id, "announce" => true},
                 attempt: 1
               )

      # The whole `meeting_created` event was deferred to this job, so a
      # terminal discard that skipped the announcement would silently notify
      # no one of the booking.
      assert_enqueued(worker: EmailWorker, args: %{"action" => "send_confirmation_emails"})

      flagged = Repo.reload!(integration)
      assert flagged.needs_reauth
      assert flagged.sync_error =~ "without permission to create meetings"
    end
  end

  # A grant the provider refused for good is the owner's to fix. The first
  # booking that meets it flags the integration and emails the owner; every
  # booking after that is refused before any call, as an expected end of the
  # job rather than one more authentication fault per booking.
  describe "perform/1 - a revoked video grant" do
    setup do
      user = insert(:user)
      _profile = insert(:profile, user: user)

      integration =
        insert(:video_integration,
          user: user,
          provider: "zoom",
          oauth_scope: "meeting:write:meeting meeting:read:meeting",
          token_expires_at: DateTime.add(DateTime.utc_now(), -3600, :second)
        )

      %{user: user, integration: integration}
    end

    defp booking(user, integration) do
      insert(:meeting,
        organizer_user_id: user.id,
        organizer_email: user.email,
        video_integration_id: integration.id
      )
    end

    test "a refused refresh discards, announces without a link and asks the owner to reconnect",
         %{user: user, integration: integration} do
      stub(ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :needs_refresh} end)

      expect(ZoomOAuthHelperMock, :refresh_access_token, fn _refresh, nil, _opts ->
        {:error, "Token refresh failed: invalid_grant"}
      end)

      meeting = booking(user, integration)

      assert {:discard, "Authentication failed"} =
               perform_job(
                 VideoRoomWorker,
                 %{"meeting_id" => meeting.id, "announce" => true},
                 attempt: 1
               )

      assert Repo.reload!(integration).needs_reauth
      assert is_nil(Repo.reload!(meeting).video_room_id)
      assert_enqueued(worker: EmailWorker, args: %{"action" => "send_confirmation_emails"})

      assert_enqueued(
        worker: EmailWorker,
        args: %{
          "action" => "send_integration_reauth_notification",
          "integration_id" => integration.id
        }
      )
    end

    test "a booking on an integration already flagged is refused without a call, as expected",
         %{user: user, integration: integration} do
      integration |> Changeset.change(needs_reauth: true) |> Repo.update!()

      expect(ZoomOAuthHelperMock, :validate_token, 0, fn _config -> {:ok, :valid} end)
      expect(ZoomOAuthHelperMock, :refresh_access_token, 0, fn _refresh, _scope, _opts -> nil end)

      meeting = booking(user, integration)

      assert {:discard, reason} =
               perform_job(
                 VideoRoomWorker,
                 %{"meeting_id" => meeting.id, "announce" => true},
                 attempt: 1
               )

      assert reason == "Video integration needs reconnecting"
      assert VideoRoomWorker.expected_outcome?(reason)
      assert_enqueued(worker: EmailWorker, args: %{"action" => "send_confirmation_emails"})
    end
  end

  describe "perform/1 - successful creation" do
    test "successfully creates a video room and updates meeting" do
      %{meeting: meeting} = setup_video_scenario()

      # Mock MiroTalk API calls: room creation and join token generation
      expect_mirotalk_success()

      assert :ok = perform_job(VideoRoomWorker, %{"meeting_id" => meeting.id})

      updated_meeting = Repo.get(MeetingSchema, meeting.id)
      assert updated_meeting.video_room_id == "https://test.mirotalk.com/join/test-room-123"
      assert updated_meeting.video_room_enabled

      # Verify calendar update was enqueued
      assert_enqueued(
        worker: CalendarEventWorker,
        args: %{"action" => "update", "meeting_id" => meeting.id}
      )
    end

    test "handles malformed API response (invalid JSON)" do
      %{meeting: meeting} = setup_video_scenario()

      # One call: room creation. validate_config/1 no longer pre-flights it.
      expect(Tymeslot.HTTPClientMock, :post, 1, fn _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 200, body: "not valid json"}}
      end)

      assert {:error, _reason} = perform_job(VideoRoomWorker, %{"meeting_id" => meeting.id})
    end

    test "fails and attaches nothing when the API response is missing the expected field" do
      %{meeting: meeting} = setup_video_scenario()

      # One call: room creation. The job must fail rather than attach a room the
      # attendees cannot join, so creation stops there and no join-URL calls
      # follow.
      expect(Tymeslot.HTTPClientMock, :post, 1, fn _url, _body, _headers, _opts ->
        {:ok,
         %Req.Response{
           status: 200,
           body: Jason.encode!(%{"unexpected" => "data"})
         }}
      end)

      # {:error, _} keeps the job retryable within max_attempts rather than
      # burying the failure behind a successful-looking :ok.
      assert {:error, :invalid_room_response} =
               perform_job(VideoRoomWorker, %{"meeting_id" => meeting.id})

      updated_meeting = Repo.get(MeetingSchema, meeting.id)
      refute updated_meeting.video_room_enabled
      assert is_nil(updated_meeting.video_room_id)
      assert is_nil(updated_meeting.meeting_url)
      assert is_nil(updated_meeting.organizer_video_url)
      assert is_nil(updated_meeting.attendee_video_url)

      refute_enqueued(worker: CalendarEventWorker)
    end

    test "handles empty API response" do
      %{meeting: meeting} = setup_video_scenario()

      # One call: room creation. validate_config/1 no longer pre-flights it.
      expect(Tymeslot.HTTPClientMock, :post, 1, fn _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 200, body: ""}}
      end)

      assert {:error, _reason} = perform_job(VideoRoomWorker, %{"meeting_id" => meeting.id})
    end

    test "snoozes a provider's 429 instead of spending an attempt on it" do
      %{meeting: meeting} = setup_video_scenario()

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 429, body: "Too Many Requests"}}
      end)

      assert {:snooze, 60} = perform_job(VideoRoomWorker, %{"meeting_id" => meeting.id})
      refute Repo.get!(MeetingSchema, meeting.id).video_room_id
    end

    test "successfully creates a Zoom video room" do
      user = insert(:user)
      _profile = insert(:profile, user: user)

      integration =
        insert(:video_integration,
          user: user,
          provider: "zoom",
          oauth_scope: "meeting:write:meeting",
          is_active: true
        )

      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          organizer_email: user.email,
          video_integration_id: integration.id
        )

      stub(ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)
      expect_zoom_success()

      assert :ok = perform_job(VideoRoomWorker, %{"meeting_id" => meeting.id})

      updated_meeting = Repo.get(MeetingSchema, meeting.id)
      assert updated_meeting.video_room_enabled
      assert updated_meeting.video_room_id =~ "12345678901"
    end

    # Emails hand each person their role's URL while the dashboard and the ICS
    # file show `meeting_url`. For Meet all three must be the same link, or an
    # attendee not signed in to Google under their booking address is sent to
    # a sign-in page instead of the room.
    test "gives every Google Meet participant the same plain meeting link" do
      user = insert(:user)
      _profile = insert(:profile, user: user)

      integration =
        insert(:video_integration,
          user: user,
          provider: "google_meet",
          oauth_scope: "https://www.googleapis.com/auth/meetings.space.created",
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
          is_active: true
        )

      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          organizer_email: user.email,
          attendee_email: "guest@example.com",
          video_integration_id: integration.id
        )

      # Booked to no calendar, so the Meet is a space of its own rather than
      # the conference Google makes on a booking's Google event.
      stub(Tymeslot.CalendarMock, :get_booking_integration_info, fn _meeting ->
        {:error, :no_integration}
      end)

      expect(Tymeslot.HTTPClientMock, :request, fn :post, _url, _body, _headers, _opts ->
        body = %{
          "name" => "spaces/NgPxrxVDQF8B",
          "meetingUri" => "https://meet.google.com/abc-defg-hij"
        }

        {:ok, %Req.Response{status: 200, body: Jason.encode!(body)}}
      end)

      assert :ok = perform_job(VideoRoomWorker, %{"meeting_id" => meeting.id})

      updated_meeting = Repo.get(MeetingSchema, meeting.id)
      assert updated_meeting.video_room_id == "NgPxrxVDQF8B"
      assert updated_meeting.meeting_url == "https://meet.google.com/abc-defg-hij"
      assert updated_meeting.organizer_video_url == "https://meet.google.com/abc-defg-hij"
      assert updated_meeting.attendee_video_url == "https://meet.google.com/abc-defg-hij"
    end

    test "video created but calendar update continues on failure (partial success)" do
      %{meeting: meeting} = setup_video_scenario()

      # Video creation succeeds
      expect_mirotalk_success()

      assert :ok = perform_job(VideoRoomWorker, %{"meeting_id" => meeting.id})

      # Video room should still be recorded even if subsequent steps fail
      updated_meeting = Repo.get(MeetingSchema, meeting.id)
      assert updated_meeting.video_room_id
      assert updated_meeting.video_room_enabled

      # Calendar update should be enqueued (if it fails, that's a separate concern)
      assert_enqueued(worker: CalendarEventWorker)
    end
  end

  describe "perform/1 - the meeting.created fan-out" do
    setup do
      scenario = setup_video_scenario()

      {:ok, webhook} =
        Webhooks.create_webhook(
          scenario.user.id,
          %{
            name: "Bookings",
            url: "https://example.com/hooks/bookings",
            events: ["meeting.created"]
          },
          recent_auth(scenario.user.id)
        )

      Map.put(scenario, :webhook, webhook)
    end

    test "dispatches meeting.created once the room exists, not just the emails", %{
      meeting: meeting
    } do
      expect_mirotalk_success()

      assert :ok =
               perform_job(VideoRoomWorker, %{
                 "meeting_id" => meeting.id,
                 "announce" => true
               })

      # The emails were never the whole event. Holding them until the room
      # exists is the point of this job; holding the webhook and dropping it is
      # not.
      assert_enqueued(worker: EmailWorker)
      run_channel_fanout()
      assert_enqueued(worker: WebhookWorker)
    end

    test "dispatches meeting.created when the room can never be created", %{user: user} do
      # A different slot from the scenario's own meeting: an organiser cannot
      # hold two confirmed meetings at one time, and the database says so.
      start_time = DateTime.utc_now() |> DateTime.add(3, :day) |> DateTime.truncate(:second)

      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          organizer_email: user.email,
          video_integration_id: nil,
          start_time: start_time,
          end_time: DateTime.add(start_time, 30, :minute)
        )

      assert {:discard, "Video integration missing"} =
               perform_job(
                 VideoRoomWorker,
                 %{"meeting_id" => meeting.id, "announce" => true},
                 attempt: 1
               )

      # The attendees get their emails without a link; the subscriber has to
      # learn about the booking all the same.
      assert_enqueued(worker: EmailWorker)
      run_channel_fanout()
      assert_enqueued(worker: WebhookWorker)
    end

    test "stays silent when the notifications have already gone out", %{meeting: meeting} do
      expect_mirotalk_success()

      assert :ok =
               perform_job(VideoRoomWorker, %{
                 "meeting_id" => meeting.id,
                 "announce" => false
               })

      # `announce: false` means the caller already announced the booking.
      # Announcing it again would deliver the attendee a second confirmation and
      # the subscriber a duplicate event.
      refute_enqueued(worker: EmailWorker)
      run_channel_fanout()
      refute_enqueued(worker: WebhookWorker)
    end
  end

  describe "perform/1 - idempotency" do
    test "duplicate execution is safe (idempotent)" do
      %{meeting: meeting} = setup_video_scenario()

      # First execution
      expect_mirotalk_success()
      assert :ok = perform_job(VideoRoomWorker, %{"meeting_id" => meeting.id})

      first_meeting = Repo.get(MeetingSchema, meeting.id)
      assert first_meeting.video_room_id

      # Second execution (simulates retry or duplicate job)
      # In the second execution, VideoRooms.add_video_room_to_meeting will detect
      # that a room is already attached and return {:ok, meeting} without
      # calling the video provider again.
      assert :ok = perform_job(VideoRoomWorker, %{"meeting_id" => meeting.id})

      # Meeting should still have a video room
      second_meeting = Repo.get(MeetingSchema, meeting.id)
      assert second_meeting.video_room_id == first_meeting.video_room_id
    end
  end

  describe "scheduling" do
    test "schedule_video_room_creation/1 enqueues job" do
      assert :ok = VideoRoomWorker.schedule_video_room_creation("123")

      assert_enqueued(
        worker: VideoRoomWorker,
        args: %{"meeting_id" => "123", "announce" => false}
      )
    end

    # Oban answers a uniqueness conflict with the existing job, flagged
    # `conflict?: true`, so a duplicate must be logged as one rather than as
    # a fresh schedule.
    test "a duplicate request logs as a duplicate and queues nothing more" do
      Logger.put_module_level(VideoRoomWorker, :info)
      on_exit(fn -> Logger.delete_module_level(VideoRoomWorker) end)

      assert :ok = VideoRoomWorker.schedule_video_room_creation("123")

      log =
        CaptureLog.capture_log([level: :info], fn ->
          assert :ok = VideoRoomWorker.schedule_video_room_creation("123")
        end)

      assert log =~ "Video room creation job already exists, skipping duplicate"
      refute log =~ "Video room creation job scheduled"
      assert [_one] = all_enqueued(worker: VideoRoomWorker)
    end

    test "schedule_video_room_creation_with_announcement/1 enqueues job" do
      assert :ok = VideoRoomWorker.schedule_video_room_creation_with_announcement("123")

      assert_enqueued(
        worker: VideoRoomWorker,
        args: %{"meeting_id" => "123", "announce" => true}
      )
    end
  end

  describe "scheduling a reschedule's room" do
    setup do
      original = %MeetingSchema{
        id: UUID.generate(),
        start_time: ~U[2026-10-01 09:00:00Z],
        end_time: ~U[2026-10-01 10:00:00Z]
      }

      %{original: original, updated: %{original | start_time: ~U[2026-10-01 09:00:00Z]}}
    end

    test "still deduplicates a job that has not run yet", %{
      original: original,
      updated: updated
    } do
      assert :ok =
               VideoRoomWorker.schedule_video_room_creation_with_reschedule_announcement(
                 updated,
                 original
               )

      assert :ok =
               VideoRoomWorker.schedule_video_room_creation_with_reschedule_announcement(
                 updated,
                 original
               )

      assert [_one] = all_enqueued(worker: VideoRoomWorker, args: %{"meeting_id" => updated.id})
    end

    # A location-only change (Zoom to Teams) and its reversal a minute later
    # carry the same args; the second must still get its room and its notice.
    test "queues a repeat of a reschedule whose first job already finished", %{
      original: original,
      updated: updated
    } do
      assert :ok =
               VideoRoomWorker.schedule_video_room_creation_with_reschedule_announcement(
                 updated,
                 original
               )

      Repo.update_all(Oban.Job, set: [state: "completed", completed_at: DateTime.utc_now()])

      assert :ok =
               VideoRoomWorker.schedule_video_room_creation_with_reschedule_announcement(
                 updated,
                 original
               )

      assert [_repeat] =
               all_enqueued(worker: VideoRoomWorker, args: %{"meeting_id" => updated.id})
    end
  end
end
