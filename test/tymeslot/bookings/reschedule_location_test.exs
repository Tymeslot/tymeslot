defmodule Tymeslot.Bookings.RescheduleLocationTest do
  @moduledoc """
  A reschedule that moves a meeting to a different location, through
  `Tymeslot.Bookings.Reschedule.execute/4`.

  The picker is the easy half. What these tests pin is the provider room in
  every direction: a video meeting moved somewhere else releases its room, a
  meeting moved onto video gets one, and a move that keeps the integration
  keeps the room.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.MeetingTestHelpers
  import Tymeslot.WorkerTestHelpers, only: [expect_mirotalk_success: 0]

  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.EmailServiceMock
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Video
  alias Tymeslot.Meetings.GuestQueries
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.MeetingTypes.LocationOption
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.{VideoRoomWorker, VideoSyncWorker}
  alias Tymeslot.ZoomOAuthHelperMock

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()
    TestMocks.stub_no_calendar_events()

    %{user: user} = create_always_bookable_profile()
    zoom = insert(:zoom_video_integration, user: user)
    mirotalk = insert(:video_integration, user: user, provider: "mirotalk", is_active: true)

    %{user: user, zoom: zoom, mirotalk: mirotalk}
  end

  defp office do
    %LocationOption{
      id: "loc-office",
      kind: :in_person,
      label: "Our office",
      position: 0
    }
  end

  defp call_me(position) do
    %LocationOption{
      id: "loc-call",
      kind: :phone,
      label: "Phone call",
      collect_from_guest: true,
      position: position
    }
  end

  defp video(id, integration, position) do
    %LocationOption{
      id: id,
      kind: :video,
      label: "Video #{id}",
      video_integration_ids: [integration.id],
      position: position
    }
  end

  defp meeting_on(user, locations, meeting_attrs, type_attrs \\ []) do
    meeting_type =
      insert(
        :meeting_type,
        Keyword.merge(
          [user: user, user_id: user.id, duration_minutes: 60, locations: locations],
          type_attrs
        )
      )

    insert_meeting_for_user(
      user,
      Map.merge(%{meeting_type_id: meeting_type.id, status: :confirmed}, meeting_attrs)
    )
  end

  defp zoom_meeting_attrs(zoom, option_id) do
    %{
      location: "https://zoom.us/j/123456789",
      location_kind: :video,
      location_option_id: option_id,
      video_integration_id: zoom.id,
      video_provider: "zoom",
      video_room_id: "123456789",
      meeting_url: "https://zoom.us/j/123456789",
      attendee_video_url: "https://zoom.us/j/123456789?role=participant",
      organizer_video_url: "https://zoom.us/s/123456789",
      video_room_enabled: true
    }
  end

  defp office_meeting_attrs do
    %{
      location: "Our office",
      location_kind: :in_person,
      location_option_id: "loc-office"
    }
  end

  defp reschedule(meeting, choice) do
    params =
      Map.merge(
        %{
          date: Date.to_string(Date.add(Date.utc_today(), 2)),
          time: "2:00 PM",
          duration: "60min",
          user_timezone: "America/New_York"
        },
        choice
      )

    assert {:ok, _updated} =
             Reschedule.execute(meeting.uid, params, meeting.organizer_user_id)

    # Read back, so every assertion is about what was persisted.
    Repo.get!(MeetingSchema, meeting.id)
  end

  describe "a reschedule that keeps the location" do
    test "leaves a video meeting's join link and room alone", %{user: user, zoom: zoom} do
      meeting =
        meeting_on(
          user,
          [office(), video("loc-zoom", zoom, 1)],
          zoom_meeting_attrs(zoom, "loc-zoom")
        )

      updated = reschedule(meeting, %{location_option_id: "loc-zoom"})

      # Re-resolving the option would have replaced the join URL with its label.
      assert updated.location == "https://zoom.us/j/123456789"
      assert updated.video_room_id == "123456789"
      assert updated.attendee_video_url == meeting.attendee_video_url

      assert_enqueued(
        worker: VideoSyncWorker,
        args: %{"meeting_id" => meeting.id, "action" => "update"}
      )

      refute_enqueued(worker: VideoSyncWorker, args: %{"action" => "release"})
      refute_enqueued(worker: VideoRoomWorker)
    end

    test "ignores an option the meeting type does not offer", %{user: user} do
      # Booked on the second option, so falling back to the first, as a new
      # booking does with an unknown id, would be visible as a move.
      meeting =
        meeting_on(user, [office(), call_me(1)], %{
          location: "Phone call (+1 555 0100)",
          location_kind: :phone,
          location_option_id: "loc-call",
          attendee_phone: "+1 555 0100"
        })

      updated = reschedule(meeting, %{location_option_id: "loc-forged"})

      assert updated.location_option_id == "loc-call"
      assert updated.location == "Phone call (+1 555 0100)"
    end

    test "never moves an ad-hoc meeting, which has no locations of its own", %{user: user} do
      # A type the ad-hoc booking's duration would match, offering a phone call.
      insert(:meeting_type,
        user: user,
        user_id: user.id,
        name: "60 Minutes",
        duration_minutes: 60,
        locations: [office(), call_me(1)]
      )

      meeting = insert_meeting_for_user(user, %{meeting_type_id: nil, location: "Café"})

      updated = reschedule(meeting, %{location_option_id: "loc-call", location_phone: "+1 555"})

      assert updated.location == "Café"
      assert updated.location_option_id == nil
      assert updated.attendee_phone == nil
    end
  end

  describe "moving between locations without video" do
    test "records the new location and the booker's number", %{user: user} do
      meeting = meeting_on(user, [office(), call_me(1)], office_meeting_attrs())

      updated =
        reschedule(meeting, %{location_option_id: "loc-call", location_phone: " +1 555 0100 "})

      assert updated.location == "Phone call (+1 555 0100)"
      assert updated.location_kind == :phone
      assert updated.location_option_id == "loc-call"
      assert updated.attendee_phone == "+1 555 0100"

      refute_enqueued(worker: VideoSyncWorker)
      refute_enqueued(worker: VideoRoomWorker)
    end

    test "a new number on the same phone option is a change", %{user: user} do
      meeting =
        meeting_on(user, [office(), call_me(1)], %{
          location: "Phone call (+1 555 0100)",
          location_kind: :phone,
          location_option_id: "loc-call",
          attendee_phone: "+1 555 0100"
        })

      updated =
        reschedule(meeting, %{location_option_id: "loc-call", location_phone: "+44 20 7946 0000"})

      assert updated.attendee_phone == "+44 20 7946 0000"
      assert updated.location == "Phone call (+44 20 7946 0000)"
    end
  end

  describe "moving a video meeting somewhere else" do
    test "detaches the room at once and deletes it on the provider", %{user: user, zoom: zoom} do
      meeting =
        meeting_on(
          user,
          [office(), video("loc-zoom", zoom, 1)],
          zoom_meeting_attrs(zoom, "loc-zoom")
        )

      updated = reschedule(meeting, %{location_option_id: "loc-office"})

      assert updated.location == "Our office"
      assert updated.location_kind == :in_person
      assert updated.video_integration_id == nil

      # No join link survives for a meeting that is no longer online, not even
      # for the moment before the provider call runs.
      assert %{
               video_room_id: nil,
               video_provider: nil,
               meeting_url: nil,
               attendee_video_url: nil,
               organizer_video_url: nil,
               video_room_enabled: false
             } = updated

      refute_enqueued(worker: VideoSyncWorker, args: %{"action" => "update"})
      refute_enqueued(worker: VideoRoomWorker)

      release_args = %{
        "action" => "release",
        "meeting_id" => meeting.id,
        "room_id" => "123456789",
        "video_provider" => "zoom",
        "video_integration_id" => zoom.id,
        "organizer_user_id" => user.id
      }

      assert_enqueued(worker: VideoSyncWorker, args: release_args)

      stub(ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

      expect(HTTPClientMock, :request, fn :delete, url, _body, _headers, _opts ->
        assert url == "https://api.zoom.us/v2/meetings/123456789"
        {:ok, %Req.Response{status: 204, body: ""}}
      end)

      assert :ok = perform_job(VideoSyncWorker, release_args)
    end

    test "moving it to another video integration releases the old room and creates a new one",
         %{user: user, zoom: zoom, mirotalk: mirotalk} do
      meeting =
        meeting_on(
          user,
          [video("loc-zoom", zoom, 0), video("loc-miro", mirotalk, 1)],
          zoom_meeting_attrs(zoom, "loc-zoom")
        )

      updated = reschedule(meeting, %{location_option_id: "loc-miro"})

      assert updated.video_integration_id == mirotalk.id
      assert updated.video_room_id == nil
      assert updated.location == "Video loc-miro"

      assert_enqueued(
        worker: VideoSyncWorker,
        args: %{
          "action" => "release",
          "room_id" => "123456789",
          "video_integration_id" => zoom.id
        }
      )

      assert_enqueued(
        worker: VideoRoomWorker,
        args: %{"meeting_id" => meeting.id, "announce" => "rescheduled"}
      )
    end

    test "picking another provider within the same option moves the room there",
         %{user: user, zoom: zoom, mirotalk: mirotalk} do
      both = %{video("loc-video", zoom, 0) | video_integration_ids: [zoom.id, mirotalk.id]}
      meeting = meeting_on(user, [office(), both], zoom_meeting_attrs(zoom, "loc-video"))

      updated =
        reschedule(meeting, %{
          location_option_id: "loc-video",
          location_video_integration_id: to_string(mirotalk.id)
        })

      assert updated.location_option_id == "loc-video"
      assert updated.video_integration_id == mirotalk.id
      assert updated.video_room_id == nil

      assert_enqueued(
        worker: VideoSyncWorker,
        args: %{
          "action" => "release",
          "room_id" => "123456789",
          "video_integration_id" => zoom.id
        }
      )

      assert_enqueued(
        worker: VideoRoomWorker,
        args: %{"meeting_id" => meeting.id, "announce" => "rescheduled"}
      )
    end

    test "keeping the option and its provider leaves the room alone",
         %{user: user, zoom: zoom, mirotalk: mirotalk} do
      # The meeting is on the option's second provider, so a reschedule that
      # re-derived the first would move it.
      both = %{video("loc-video", zoom, 0) | video_integration_ids: [mirotalk.id, zoom.id]}
      meeting = meeting_on(user, [office(), both], zoom_meeting_attrs(zoom, "loc-video"))

      updated =
        reschedule(meeting, %{
          location_option_id: "loc-video",
          location_video_integration_id: to_string(zoom.id)
        })

      assert updated.video_integration_id == zoom.id
      assert updated.video_room_id == "123456789"
      refute_enqueued(worker: VideoSyncWorker, args: %{"action" => "release"})
      refute_enqueued(worker: VideoRoomWorker)
    end

    test "moving between two options on the same integration keeps the room",
         %{user: user, zoom: zoom} do
      meeting =
        meeting_on(
          user,
          [video("loc-zoom", zoom, 0), video("loc-zoom-long", zoom, 1)],
          zoom_meeting_attrs(zoom, "loc-zoom")
        )

      updated = reschedule(meeting, %{location_option_id: "loc-zoom-long"})

      assert updated.location_option_id == "loc-zoom-long"
      assert updated.video_room_id == "123456789"
      assert updated.location == "https://zoom.us/j/123456789"

      assert_enqueued(
        worker: VideoSyncWorker,
        args: %{"meeting_id" => meeting.id, "action" => "update"}
      )

      refute_enqueued(worker: VideoSyncWorker, args: %{"action" => "release"})
      refute_enqueued(worker: VideoRoomWorker)
    end
  end

  describe "moving a meeting onto video" do
    test "creates a room on the chosen integration", %{user: user, zoom: zoom} do
      meeting = meeting_on(user, [office(), video("loc-zoom", zoom, 1)], office_meeting_attrs())

      updated = reschedule(meeting, %{location_option_id: "loc-zoom"})

      assert updated.video_integration_id == zoom.id
      assert updated.location_kind == :video

      assert_enqueued(
        worker: VideoRoomWorker,
        args: %{"meeting_id" => meeting.id, "announce" => "rescheduled"}
      )

      refute_enqueued(worker: VideoSyncWorker)
    end

    test "tells the attendee about the move once the join link exists, not before",
         %{user: user, mirotalk: mirotalk} do
      test_pid = self()

      stub(EmailServiceMock, :send_reschedule_email_to_organizer, fn _email, _details ->
        {:ok, :sent}
      end)

      stub(EmailServiceMock, :send_reschedule_email_to_attendee, fn _email, details ->
        send(test_pid, {:reschedule_emails, details})
        {:ok, :sent}
      end)

      meeting =
        meeting_on(user, [office(), video("loc-miro", mirotalk, 1)], office_meeting_attrs())

      updated = reschedule(meeting, %{location_option_id: "loc-miro"})

      # Sent now, the email would have no room to link to.
      Oban.drain_queue(queue: :emails)
      refute_received {:reschedule_emails, _details}

      [job] = all_enqueued(worker: VideoRoomWorker)
      expect_mirotalk_success()

      assert :ok = perform_job(VideoRoomWorker, job.args)

      Oban.drain_queue(queue: :emails)
      assert_received {:reschedule_emails, details}
      assert details.attendee_video_url =~ "https://test.mirotalk.com/join/test-room-123"
      assert details.original_start_time == meeting.start_time
      assert details.start_time == updated.start_time
      Oban.drain_queue(queue: :emails)
      refute_received {:reschedule_emails, _details}
    end

    # The room job sends the reschedule notices; the guests' answers were for
    # the old time and are cleared with the move, not left standing until
    # then as acceptances of a time nobody put to them.
    test "the guests answer again as soon as the move commits, while the room is on its way",
         %{user: user, mirotalk: mirotalk} do
      meeting =
        meeting_on(user, [office(), video("loc-miro", mirotalk, 1)], office_meeting_attrs())

      {:ok, [guest]} = Guests.create_for_meeting(meeting.id, ["guest@example.com"])
      {:ok, _guest} = GuestQueries.mark_confirmation_sent(guest, DateTime.utc_now(:second))
      {:ok, _guest} = GuestQueries.update_rsvp(guest, %{status: :accepted})

      reschedule(meeting, %{location_option_id: "loc-miro"})

      assert [_room_job] = all_enqueued(worker: VideoRoomWorker)

      assert [%{status: :pending, responded_at: nil}] =
               GuestQueries.list_for_meeting(meeting.id)
    end

    # The second reschedule keeps the location, but the room the first one
    # asked for is not there yet: sent at once, its email would carry no link,
    # and the first room job rightly drops the announcement it owed, which is
    # now stale.
    test "a time-only reschedule while the room is on its way waits for the link too",
         %{user: user, mirotalk: mirotalk} do
      test_pid = self()

      stub(EmailServiceMock, :send_reschedule_email_to_organizer, fn _email, _details ->
        {:ok, :sent}
      end)

      stub(EmailServiceMock, :send_reschedule_email_to_attendee, fn _email, details ->
        send(test_pid, {:reschedule_emails, details})
        {:ok, :sent}
      end)

      meeting =
        meeting_on(user, [office(), video("loc-miro", mirotalk, 1)], office_meeting_attrs())

      reschedule(meeting, %{location_option_id: "loc-miro"})

      later =
        reschedule(meeting, %{
          date: Date.to_string(Date.add(Date.utc_today(), 3)),
          location_option_id: "loc-miro"
        })

      Oban.drain_queue(queue: :emails)
      refute_received {:reschedule_emails, _details}

      [first_job, second_job] = Enum.sort_by(all_enqueued(worker: VideoRoomWorker), & &1.id)
      expect_mirotalk_success()

      assert :ok = perform_job(VideoRoomWorker, second_job.args)
      assert :ok = perform_job(VideoRoomWorker, first_job.args)

      Oban.drain_queue(queue: :emails)
      assert_received {:reschedule_emails, details}
      assert details.attendee_video_url =~ "https://test.mirotalk.com/join/test-room-123"
      assert details.start_time == later.start_time
      Oban.drain_queue(queue: :emails)
      refute_received {:reschedule_emails, _details}
    end

    test "tells the attendee straight away when no room is on its way",
         %{user: user, zoom: zoom} do
      test_pid = self()

      stub(EmailServiceMock, :send_reschedule_email_to_organizer, fn _email, _details ->
        {:ok, :sent}
      end)

      stub(EmailServiceMock, :send_reschedule_email_to_attendee, fn _email, details ->
        send(test_pid, {:reschedule_emails, details})
        {:ok, :sent}
      end)

      meeting =
        meeting_on(
          user,
          [video("loc-zoom", zoom, 0), video("loc-zoom-long", zoom, 1)],
          zoom_meeting_attrs(zoom, "loc-zoom")
        )

      reschedule(meeting, %{location_option_id: "loc-zoom-long"})

      Oban.drain_queue(queue: :emails)
      assert_received {:reschedule_emails, %{attendee_video_url: url}}
      assert url =~ "https://zoom.us/j/123456789"
    end

    test "leaves room creation to the approval when the move re-enters the gate",
         %{user: user, zoom: zoom} do
      meeting =
        meeting_on(
          user,
          [office(), video("loc-zoom", zoom, 1)],
          office_meeting_attrs(),
          requires_approval: true,
          approval_window_hours: 12
        )

      updated = reschedule(meeting, %{location_option_id: "loc-zoom"})

      assert updated.status == :awaiting_approval
      assert updated.video_integration_id == zoom.id
      refute_enqueued(worker: VideoRoomWorker)
    end

    test "leaves room creation to the payment when the booking is not yet paid for",
         %{user: user, zoom: zoom} do
      meeting =
        meeting_on(
          user,
          [office(), video("loc-zoom", zoom, 1)],
          Map.put(office_meeting_attrs(), :status, :awaiting_payment)
        )

      updated = reschedule(meeting, %{location_option_id: "loc-zoom"})

      assert updated.status == :awaiting_payment
      assert updated.video_integration_id == zoom.id
      refute_enqueued(worker: VideoRoomWorker)
    end

    test "still releases the old room when the move re-enters the gate",
         %{user: user, zoom: zoom} do
      meeting =
        meeting_on(
          user,
          [office(), video("loc-zoom", zoom, 1)],
          zoom_meeting_attrs(zoom, "loc-zoom"),
          requires_approval: true,
          approval_window_hours: 12
        )

      updated = reschedule(meeting, %{location_option_id: "loc-office"})

      assert updated.status == :awaiting_approval
      assert updated.video_room_id == nil

      assert_enqueued(
        worker: VideoSyncWorker,
        args: %{"action" => "release", "room_id" => "123456789"}
      )
    end
  end

  # The meeting type's location keeps naming an integration the host has
  # since disconnected, until the host next edits it. Resolving that id would
  # point the meeting at a row that no longer exists, which the foreign key
  # refuses, failing the whole reschedule.
  describe "a video location whose integration was since disconnected" do
    test "keeping the location leaves the room and its join link alone",
         %{user: user, zoom: zoom} do
      meeting =
        meeting_on(
          user,
          [office(), video("loc-zoom", zoom, 1)],
          zoom_meeting_attrs(zoom, "loc-zoom")
        )

      assert {:ok, :deleted} = Video.delete_integration(user.id, zoom.id)

      updated = reschedule(meeting, %{location_option_id: "loc-zoom"})

      assert updated.video_integration_id == nil
      assert updated.video_room_id == "123456789"
      assert updated.attendee_video_url == meeting.attendee_video_url
      refute_enqueued(worker: VideoSyncWorker, args: %{"action" => "release"})
      refute_enqueued(worker: VideoRoomWorker)
    end

    test "moving onto it records the location without promising a room",
         %{user: user, zoom: zoom} do
      meeting = meeting_on(user, [office(), video("loc-zoom", zoom, 1)], office_meeting_attrs())

      assert {:ok, :deleted} = Video.delete_integration(user.id, zoom.id)

      updated = reschedule(meeting, %{location_option_id: "loc-zoom"})

      assert updated.location_option_id == "loc-zoom"
      assert updated.location_kind == :video
      assert updated.video_integration_id == nil
      refute_enqueued(worker: VideoRoomWorker)
    end
  end
end
