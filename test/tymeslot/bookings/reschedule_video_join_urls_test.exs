defmodule Tymeslot.Bookings.RescheduleVideoJoinUrlsTest do
  @moduledoc """
  Join links whose validity depends on the meeting time must follow the meeting
  when it is rescheduled.

  A Jitsi server with token authentication admits a participant only until
  four hours after the start time the token was minted for. The links are
  minted once, when the room is attached, and then stored and reused by the
  reschedule email, the agenda and webhook payloads, so a meeting moved a week
  later would otherwise hand both participants links that have already
  expired by the time the meeting starts.

  Every reschedule here goes through `Reschedule.execute/4` against the real
  email service, so the link the attendee is sent is the one asserted on.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :bookings
  @moduletag :integrations
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Ecto.UUID
  alias Joken.Signer
  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.Integrations.Video
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.VideoRoomAttachment
  alias Tymeslot.Meetings.VideoRooms
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.TestMocks

  @app_id "tymeslot"
  @secret "jitsi-shared-secret-of-at-least-32-bytes"
  @grace_seconds 4 * 60 * 60
  @jitsi_server "https://meet.example.com"

  # Links a refresh would never produce, so a test can tell "left alone" apart
  # from "rebuilt into something identical".
  @stored_organizer_url "https://stored.example.com/organiser-link"
  @stored_attendee_url "https://stored.example.com/attendee-link"

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()
    # The reschedule submit re-reads the host's connected calendars
    # (`Tymeslot.Bookings.CalendarCheck`); these tests are about a host with
    # nothing else in their diary.
    TestMocks.stub_no_calendar_events()

    with_scoped_config(:tymeslot, :email_service_module, Tymeslot.Emails.EmailService)

    %{user: user} = create_always_bookable_profile()

    %{user: user}
  end

  describe "a Jitsi room still being made as its booking moves" do
    # The room was asked for at the old time, and the booking moved before it
    # was attached.
    test "a room attached after the booking moved carries links for the new time", %{user: user} do
      integration = create_jitsi(user, client_id: @app_id, client_secret: @secret)
      read = insert_meeting(user, %{video_integration_id: integration.id})
      new_start = DateTime.add(read.start_time, 7, :day)

      assert {:ok, _moved} =
               Reschedule.execute(read.uid, reschedule_params_for(new_start), user.id)

      assert {:ok, attached} =
               VideoRoomAttachment.persist(read, %{
                 meeting_url: "https://meet.example.com/late-room",
                 video_room_id: "late-room",
                 video_provider: "jitsi",
                 video_room_enabled: true,
                 video_room_created_at: DateTime.utc_now(),
                 organizer_video_url: @stored_organizer_url,
                 attendee_video_url: @stored_attendee_url
               })

      for url <- [attached.organizer_video_url, attached.attendee_video_url] do
        claims = verified_claims(url)
        assert claims["room"] == "late-room"
        assert claims["exp"] == DateTime.to_unix(new_start) + @grace_seconds
      end
    end
  end

  describe "a Jitsi booking with token credentials" do
    setup %{user: user} do
      integration = create_jitsi(user, client_id: @app_id, client_secret: @secret)
      meeting = insert_meeting(user, %{video_integration_id: integration.id})

      assert {:ok, attached} = VideoRooms.add_video_room_to_meeting(meeting.id)

      # Anchors the test: the links really are time-bound before the move.
      assert verified_claims(attached.attendee_video_url)["exp"] ==
               DateTime.to_unix(attached.start_time) + @grace_seconds

      %{meeting: attached}
    end

    test "mints both join links again for the new start time, in the same room", %{
      user: user,
      meeting: meeting
    } do
      new_start = DateTime.add(meeting.start_time, 7, :day)

      assert {:ok, updated} =
               Reschedule.execute(meeting.uid, reschedule_params_for(new_start), user.id)

      assert DateTime.compare(updated.start_time, new_start) == :eq

      {:ok, stored} = MeetingQueries.get_meeting(meeting.id)

      assert stored.meeting_url == meeting.meeting_url
      assert stored.video_room_id == meeting.video_room_id

      organiser = verified_claims(stored.organizer_video_url)
      attendee = verified_claims(stored.attendee_video_url)

      expected_exp = DateTime.to_unix(new_start) + @grace_seconds
      assert organiser["exp"] == expected_exp
      assert attendee["exp"] == expected_exp

      assert organiser["context"]["user"]["moderator"] == true
      assert attendee["context"]["user"]["moderator"] == false
      assert organiser["room"] == meeting.video_room_id
      assert attendee["room"] == meeting.video_room_id

      # The caller is handed the refreshed meeting, not the stale one.
      assert updated.organizer_video_url == stored.organizer_video_url
      assert updated.attendee_video_url == stored.attendee_video_url
    end

    test "sends the attendee the refreshed link in the reschedule email", %{
      user: user,
      meeting: meeting
    } do
      new_start = DateTime.add(meeting.start_time, 7, :day)

      assert {:ok, _updated} =
               Reschedule.execute(meeting.uid, reschedule_params_for(new_start), user.id)

      {:ok, stored} = MeetingQueries.get_meeting(meeting.id)
      refute stored.attendee_video_url == meeting.attendee_video_url

      attendee_email = delivered_emails()[meeting.attendee_email]

      assert attendee_email.html_body =~ stored.attendee_video_url
      refute attendee_email.html_body =~ meeting.attendee_video_url
      assert attendee_email.html_body =~ "New link for the new time"
      refute attendee_email.html_body =~ "Same link, new time"
    end
  end

  describe "bookings whose join links do not depend on the meeting time" do
    test "leaves a kMeet booking's stored links alone", %{user: user} do
      {:ok, integration} =
        Video.create_integration(user.id, :kmeet, %{name: "My kMeet"}, recent_auth(user.id))

      meeting =
        insert_meeting(
          user,
          stored_room_attrs(integration, "kmeet", "https://kmeet.infomaniak.com/0123456789abcdef")
        )

      assert_links_untouched_by_reschedule(user, meeting)
    end

    test "leaves a Jitsi booking without credentials alone", %{user: user} do
      integration = create_jitsi(user, [])

      meeting =
        insert_meeting(
          user,
          stored_room_attrs(integration, "jitsi", @jitsi_server <> "/0123456789abcdef")
        )

      assert_links_untouched_by_reschedule(user, meeting)
    end
  end

  describe "a Jitsi booking whose integration can no longer be used" do
    test "quietly keeps the stored links when the integration is inactive", %{user: user} do
      LogCapture.attach(scope: :test)

      integration = create_jitsi(user, client_id: @app_id, client_secret: @secret)

      assert {:ok, %{is_active: false}} =
               Video.set_integration_active(user.id, integration.id, false)

      meeting =
        insert_meeting(
          user,
          stored_room_attrs(integration, "jitsi", @jitsi_server <> "/0123456789abcdef")
        )

      assert_links_untouched_by_reschedule(user, meeting)
      refute_refresh_failure_logged()
    end

    test "quietly keeps the stored links when the integration was deleted", %{user: user} do
      LogCapture.attach(scope: :test)

      integration = create_jitsi(user, client_id: @app_id, client_secret: @secret)

      meeting =
        insert_meeting(
          user,
          stored_room_attrs(integration, "jitsi", @jitsi_server <> "/0123456789abcdef")
        )

      assert {:ok, :deleted} = Video.delete_integration(user.id, integration.id)

      assert_links_untouched_by_reschedule(user, meeting)
      refute_refresh_failure_logged()
    end
  end

  describe "a refresh that fails" do
    test "keeps the stored links when building a link raises, and logs no secret or token",
         %{user: user} do
      LogCapture.attach(scope: :test)

      integration = create_jitsi(user, client_id: @app_id, client_secret: @secret)

      # A room with no URL cannot carry a token, so building the link raises
      # inside the provider.
      meeting = insert_meeting(user, stored_room_attrs(integration, "jitsi", nil))

      assert_links_untouched_by_reschedule(user, meeting)

      events = LogCapture.drain()
      event = refresh_failure_event(events)
      assert LogCapture.user_metadata(event)[:meeting_id] == meeting.id
      assert LogCapture.user_metadata(event)[:reason] == "FunctionClauseError"
      refute_secret_or_token_logged(events)
    end

    test "keeps the stored links when the room cannot be rebuilt, and logs no secret or token",
         %{user: user} do
      LogCapture.attach(scope: :test)

      integration = create_jitsi(user, client_id: @app_id, client_secret: @secret)

      # A blank room id, as a row written outside the changeset could hold,
      # leaves nothing to rebuild the room's context from: the rebuild answers
      # with an error rather than raising.
      meeting =
        insert_meeting(
          user,
          %{
            stored_room_attrs(integration, "jitsi", @jitsi_server <> "/0123456789abcdef")
            | video_room_id: ""
          }
        )

      assert_links_untouched_by_reschedule(user, meeting)

      events = LogCapture.drain()
      event = refresh_failure_event(events)
      assert LogCapture.user_metadata(event)[:meeting_id] == meeting.id
      # An atom rather than an exception name: the error tuple was logged, not
      # rescued.
      assert LogCapture.user_metadata(event)[:reason] == :unexpected_error
      refute_secret_or_token_logged(events)
    end
  end

  describe "a Jitsi booking rescheduled back into the approval gate" do
    test "holds the request with links minted for the new start time", %{user: user} do
      integration = create_jitsi(user, client_id: @app_id, client_secret: @secret)

      meeting_type =
        insert(:meeting_type,
          user: user,
          user_id: user.id,
          requires_approval: true,
          approval_window_hours: 12
        )

      meeting =
        insert_meeting(user, %{
          video_integration_id: integration.id,
          meeting_type_id: meeting_type.id
        })

      assert {:ok, attached} = VideoRooms.add_video_room_to_meeting(meeting.id)
      new_start = DateTime.add(attached.start_time, 7, :day)

      assert {:ok, updated} =
               Reschedule.execute(meeting.uid, reschedule_params_for(new_start), user.id)

      {:ok, stored} = MeetingQueries.get_meeting(meeting.id)

      # Approval keeps whatever room is already attached, so links left pinned
      # to the old time here would never be rebuilt.
      assert updated.status == :awaiting_approval
      assert stored.status == :awaiting_approval
      assert stored.video_room_id == attached.video_room_id

      expected_exp = DateTime.to_unix(new_start) + @grace_seconds
      organiser = verified_claims(stored.organizer_video_url)
      attendee = verified_claims(stored.attendee_video_url)

      assert organiser["exp"] == expected_exp
      assert attendee["exp"] == expected_exp
      assert organiser["context"]["user"]["moderator"] == true
      assert attendee["context"]["user"]["moderator"] == false
    end
  end

  # ----- helpers -----

  # Drained in one go rather than awaited: `LogCapture.await_log/1` discards
  # every event it skips on the way to a match, and those are exactly the
  # ones the leak assertion below must also see. Logging is synchronous, so
  # everything the reschedule logged has already arrived.
  defp refresh_failure_event(events) do
    event = Enum.find(events, &(LogCapture.dump(&1) =~ "Could not refresh join links"))
    assert event, "expected the refresh failure to be logged"
    event
  end

  # Every event captured during the test, not only the failure warning: a
  # secret or token leaking through any other log line is just as bad.
  defp refute_secret_or_token_logged(events) do
    dumps = Enum.map(events, &LogCapture.dump/1)

    assert dumps != []
    refute Enum.any?(dumps, &(&1 =~ @secret))
    refute Enum.any?(dumps, &(&1 =~ "eyJ"))
  end

  # A booking with no usable integration is an ordinary state, not a fault.
  defp refute_refresh_failure_logged do
    refute Enum.any?(LogCapture.drain(), &(LogCapture.dump(&1) =~ "Could not refresh join links"))
  end

  defp assert_links_untouched_by_reschedule(user, meeting) do
    new_start = DateTime.add(meeting.start_time, 7, :day)

    assert {:ok, updated} =
             Reschedule.execute(meeting.uid, reschedule_params_for(new_start), user.id)

    {:ok, stored} = MeetingQueries.get_meeting(meeting.id)

    assert DateTime.compare(stored.start_time, new_start) == :eq
    assert stored.organizer_video_url == @stored_organizer_url
    assert stored.attendee_video_url == @stored_attendee_url
    assert stored.meeting_url == meeting.meeting_url
    assert stored.video_room_id == meeting.video_room_id
    assert updated.attendee_video_url == @stored_attendee_url

    attendee_email = delivered_emails()[meeting.attendee_email]
    assert attendee_email.html_body =~ "Same link, new time"
    refute attendee_email.html_body =~ "New link for the new time"
  end

  defp stored_room_attrs(integration, provider, meeting_url) do
    %{
      video_integration_id: integration.id,
      video_provider: provider,
      video_room_id: "0123456789abcdef",
      video_room_enabled: true,
      meeting_url: meeting_url,
      organizer_video_url: @stored_organizer_url,
      attendee_video_url: @stored_attendee_url
    }
  end

  defp create_jitsi(user, credentials) do
    attrs =
      Map.merge(%{name: "Our Jitsi", base_url: @jitsi_server}, Map.new(credentials))

    {:ok, integration} = Video.create_integration(user.id, :jitsi, attrs, recent_auth(user.id))
    integration
  end

  defp insert_meeting(user, attrs) do
    start_time = future_hour(3)

    insert(
      :meeting,
      Map.merge(
        %{
          uid: UUID.generate(),
          organizer_user_id: user.id,
          organizer_email: user.email,
          start_time: start_time,
          end_time: DateTime.add(start_time, 60, :minute),
          duration: 60,
          status: :confirmed
        },
        attrs
      )
    )
  end

  # A fixed whole hour, so the open schedule's slot grid always contains the
  # time. Whole, because the grid is hourly; fixed, because carrying today's
  # hour forward made the test depend on when it ran: the host is bookable
  # 00:00–23:59, so an hour-long slot starting at 23:00 local time runs a
  # minute past the end of the day and is not offered, and every reschedule
  # here came back `{:error, :slot_taken}` for a run started late in the
  # evening. 09:00 UTC is the middle of the working day in the Europe/Berlin
  # zone these tests book in, whichever side of a DST change they run on.
  defp future_hour(days) do
    %{
      DateTime.add(DateTime.utc_now(), days, :day)
      | hour: 9,
        minute: 0,
        second: 0,
        microsecond: {0, 0}
    }
  end

  defp reschedule_params_for(%DateTime{} = target_utc) do
    in_berlin = DateTime.shift_zone!(target_utc, "Europe/Berlin")

    %{
      date: Date.to_iso8601(DateTime.to_date(in_berlin)),
      time: Calendar.strftime(in_berlin, "%H:%M"),
      duration: "60min",
      user_timezone: "Europe/Berlin"
    }
  end

  # The notices go out from an email job, so the queue is run first.
  defp delivered_emails do
    Oban.drain_queue(queue: :emails)
    assert_received {:email, first}
    assert_received {:email, second}

    Map.new([first, second], fn email ->
      {email.to |> hd() |> elem(1), email}
    end)
  end

  # Verifying against the configured secret also proves the token is signed
  # with it.
  defp verified_claims(url) do
    %URI{query: query} = URI.parse(url)
    %{"jwt" => token} = URI.decode_query(query)

    assert {:ok, claims} = Joken.verify(token, Signer.create("HS256", @secret))
    claims
  end
end
