defmodule TymeslotWeb.MeetingCalendarControllerTest do
  @moduledoc """
  Covers the public per-meeting `.ics` download served from the booking
  confirmation screen: the happy-path attachment, the IDOR guard (a UID only
  resolves under its own organiser's username), unknown-resource 404s,
  cancelled-meeting 404s, `.ics` body content correctness, and the per-IP
  rate limit. A group seat's and a guest's own entries, under their tokens,
  are held to the same.
  """
  use TymeslotWeb.ConnCase, async: true

  @moduletag :controllers
  @moduletag :meetings

  import Tymeslot.AddressFormTestHelpers
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Ecto.UUID
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter

  defp confirmed_meeting(attrs) do
    start_time = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.truncate(:second)
    end_time = DateTime.add(start_time, 3600)

    insert(
      :meeting,
      Keyword.merge(
        [status: :confirmed, start_time: start_time, end_time: end_time],
        attrs
      )
    )
  end

  defp google_params(conn) do
    assert [location] = get_resp_header(conn, "location")
    assert "https://calendar.google.com/calendar/render?" <> query = location
    URI.decode_query(query)
  end

  @unavailable "This meeting can&#39;t be added to a calendar"

  # The refusal a browser shows: an HTML page with the status kept.
  defp refusal_page(conn, status) do
    assert html_response(conn, status) =~ "<h1"
    conn.resp_body
  end

  describe "GET /:username/meeting/:meeting_uid/calendar.ics" do
    test "returns a downloadable iCalendar for the organiser's own meeting", %{conn: conn} do
      user = insert(:user)
      profile = insert(:profile, user: user, username: "hostname")
      meeting = confirmed_meeting(organizer_user: user, title: "Strategy Session")

      conn = get(conn, ~p"/#{profile.username}/meeting/#{meeting.uid}/calendar.ics")

      assert conn.status == 200
      assert conn |> get_resp_header("content-type") |> List.first() =~ "text/calendar"

      assert conn |> get_resp_header("content-disposition") |> List.first() =~
               ~s(attachment; filename="meeting-#{meeting.uid}.ics")

      assert conn.resp_body =~ "BEGIN:VCALENDAR"
      assert conn.resp_body =~ "BEGIN:VEVENT"
      assert conn.resp_body =~ "SUMMARY"
      assert conn.resp_body =~ "Strategy Session"
      # The event is the same one the organiser's calendar holds, so it carries
      # the calendar uid; the booking's uid appears only in the link used here.
      assert conn.resp_body =~ "UID:#{meeting.calendar_uid}@"
      refute conn.resp_body =~ "UID:#{meeting.uid}@"
    end

    test "404s when the meeting belongs to a different organiser (IDOR guard)", %{conn: conn} do
      attacker = insert(:user)
      attacker_profile = insert(:profile, user: attacker, username: "attacker")

      victim = insert(:user)
      victim_meeting = confirmed_meeting(organizer_user: victim)

      conn =
        get(conn, ~p"/#{attacker_profile.username}/meeting/#{victim_meeting.uid}/calendar.ics")

      assert conn.status == 404
    end

    test "404s for an unknown meeting UID under a real username", %{conn: conn} do
      profile = insert(:profile, user: insert(:user), username: "realhost")

      conn = get(conn, ~p"/#{profile.username}/meeting/#{UUID.generate()}/calendar.ics")

      assert conn.status == 404
    end

    test "404s for an unknown username", %{conn: conn} do
      meeting = confirmed_meeting(organizer_user: insert(:user))

      conn = get(conn, ~p"/nobody/meeting/#{meeting.uid}/calendar.ics")

      assert conn.status == 404
    end

    test "404s for a cancelled meeting so a stale public link can't confirm a booking existed",
         %{conn: conn} do
      user = insert(:user)
      profile = insert(:profile, user: user, username: "cancelledhost")
      meeting = confirmed_meeting(organizer_user: user, status: :cancelled)

      conn = get(conn, ~p"/#{profile.username}/meeting/#{meeting.uid}/calendar.ics")

      assert refusal_page(conn, 404) =~ @unavailable
    end

    test "404s for a confirmed meeting with a pending reschedule request, since the slot is void",
         %{conn: conn} do
      user = insert(:user)
      profile = insert(:profile, user: user, username: "pendingreschedulehost")

      meeting =
        confirmed_meeting(
          organizer_user: user,
          reschedule_requested_at: DateTime.utc_now(:second)
        )

      conn = get(conn, ~p"/#{profile.username}/meeting/#{meeting.uid}/calendar.ics")

      assert conn.status == 404
    end

    test "404s for an awaiting-payment meeting that never became a real booking", %{conn: conn} do
      user = insert(:user)
      profile = insert(:profile, user: user, username: "unpaidhost")
      meeting = confirmed_meeting(organizer_user: user, status: :awaiting_payment)

      conn = get(conn, ~p"/#{profile.username}/meeting/#{meeting.uid}/calendar.ics")

      assert conn.status == 404
    end

    test "still exports a pending meeting, matching the active-booking definition used elsewhere",
         %{conn: conn} do
      user = insert(:user)
      profile = insert(:profile, user: user, username: "pendinghost")
      meeting = confirmed_meeting(organizer_user: user, status: :pending)

      conn = get(conn, ~p"/#{profile.username}/meeting/#{meeting.uid}/calendar.ics")

      assert conn.status == 200
      assert conn.resp_body =~ "BEGIN:VEVENT"
    end

    test "attendee_video_url takes precedence over the generic meeting_url, and description plus custom answers reach the .ics body",
         %{conn: conn} do
      user = insert(:user)
      profile = insert(:profile, user: user, username: "detailhost")

      meeting =
        confirmed_meeting(
          organizer_user: user,
          attendee_message: nil,
          attendee_video_url: "https://video.tymeslot.test/room-xyz789",
          meeting_url: "https://organizer-calendar.example.com/generic-link",
          description: "Bring your laptop and the signed contract.",
          custom_fields_snapshot: [
            %{"id" => "f1", "type" => "short_text", "label" => "Company name"}
          ],
          custom_field_answers: %{"f1" => "Acme Corp"}
        )

      conn = get(conn, ~p"/#{profile.username}/meeting/#{meeting.uid}/calendar.ics")

      assert conn.status == 200

      # Unfold RFC 5545 line-continuations (CRLF + single space) so
      # assertions don't depend on where a long property value happens to
      # wrap.
      body = String.replace(conn.resp_body, "\r\n ", "")

      assert body =~ "https://video.tymeslot.test/room-xyz789"
      refute body =~ "https://organizer-calendar.example.com/generic-link"
      assert body =~ "Bring your laptop and the signed contract."
      assert body =~ "Company name: Acme Corp"
    end

    test "leaves out a question the guest did not answer", %{conn: conn} do
      user = insert(:user)
      profile = insert(:profile, user: user, username: "skippedhost")

      meeting =
        confirmed_meeting(
          organizer_user: user,
          custom_fields_snapshot: [
            %{"id" => "f1", "type" => "short_text", "label" => "Company name"},
            %{"id" => "f2", "type" => "short_text", "label" => "Phone"}
          ],
          custom_field_answers: %{"f1" => "Acme Corp", "f2" => ""}
        )

      conn = get(conn, ~p"/#{profile.username}/meeting/#{meeting.uid}/calendar.ics")
      body = String.replace(conn.resp_body, "\r\n ", "")

      assert body =~ "Company name: Acme Corp"
      refute body =~ "Phone"
    end

    test "returns 429 when the per-IP rate limit is exceeded", %{conn: conn} do
      # Pin a dedicated remote IP so the bucket is isolated from the other
      # tests in this file (which use the default 127.0.0.1). `Plug.RemoteIp`
      # leaves an explicitly-set `remote_ip` untouched when no trusted
      # forwarded headers are present, so `ClientIP.get/1` resolves to exactly
      # this address — matching the bucket we pre-fill here.
      rate_limit_ip = {203, 0, 113, 9}
      for _i <- 1..60, do: RateLimiter.check(:meeting_ics, "203.0.113.9")

      profile = insert(:profile, user: insert(:user), username: "throttledhost")

      conn =
        get(
          %{conn | remote_ip: rate_limit_ip},
          ~p"/#{profile.username}/meeting/#{UUID.generate()}/calendar.ics"
        )

      assert refusal_page(conn, 429) =~ "Too many attempts"
    end
  end

  describe "a group meeting" do
    setup do
      user = insert(:user)
      profile = insert(:profile, user: user, username: "grouphost")
      start_time = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.truncate(:second)

      meeting =
        insert(:group_meeting,
          organizer_user: user,
          title: "Pottery Workshop",
          status: :confirmed,
          start_time: start_time,
          end_time: DateTime.add(start_time, 3600)
        )

      seat =
        insert(:participant,
          meeting: meeting,
          name: "Bea Booker",
          email: "bea@example.com",
          locale: "de"
        )

      %{profile: profile, meeting: meeting, seat: seat}
    end

    test "a seat's token downloads the participant's own calendar entry",
         %{conn: conn, meeting: meeting, seat: seat} do
      conn = get(conn, ~p"/seat/#{seat.management_token}/calendar.ics")

      assert conn.status == 200
      assert conn |> get_resp_header("content-type") |> List.first() =~ "text/calendar"

      # The token is a credential: it names neither the file nor the event.
      assert conn |> get_resp_header("content-disposition") |> List.first() ==
               ~s(attachment; filename="meeting.ics")

      body = String.replace(conn.resp_body, "\r\n ", "")

      # The seat's own UID, the one its emails invite to, never the slot's.
      assert body =~ "UID:#{seat.id}@"
      refute body =~ meeting.calendar_uid
      refute body =~ meeting.uid
      assert body =~ ~s(ATTENDEE;SCHEDULE-AGENT=CLIENT;CN="Bea Booker":mailto:bea@example.com)
      # Written in the participant's language, not the slot row's.
      assert body =~ "LANGUAGE=de"
      assert body =~ "Pottery Workshop"
    end

    test "the shared slot's own uid exports nothing",
         %{conn: conn, profile: profile, meeting: meeting} do
      conn = get(conn, ~p"/#{profile.username}/meeting/#{meeting.uid}/calendar.ics")

      assert conn.status == 404
    end

    test "404s for a seat its participant has given up", %{conn: conn, meeting: meeting} do
      gone = insert(:participant, meeting: meeting, cancelled_at: DateTime.utc_now(:second))

      conn = get(conn, ~p"/seat/#{gone.management_token}/calendar.ics")

      assert conn.status == 404
    end

    test "404s for a seat on a meeting the host cancelled", %{
      conn: conn,
      meeting: meeting,
      seat: seat
    } do
      meeting |> Changeset.change(status: :cancelled) |> Repo.update!()

      conn = get(conn, ~p"/seat/#{seat.management_token}/calendar.ics")

      assert conn.status == 404
    end

    test "a refused seat's page is in the form its host addresses guests in", %{
      conn: conn,
      profile: profile,
      meeting: meeting,
      seat: seat
    } do
      profile |> Changeset.change(guest_address_form: "informal") |> Repo.update!()
      gone = insert(:participant, meeting: meeting, cancelled_at: DateTime.utc_now(:second))
      assert_refused_informally(conn, ~p"/seat/#{gone.management_token}/calendar.ics")

      meeting |> Changeset.change(status: :cancelled) |> Repo.update!()
      assert_refused_informally(conn, ~p"/seat/#{seat.management_token}/calendar.ics")
    end

    test "404s for a token naming no seat", %{conn: conn} do
      conn = get(conn, ~p"/seat/not-a-real-token/calendar.ics")

      assert conn.status == 404
    end
  end

  describe "GET /:username/meeting/:meeting_uid/google-calendar" do
    setup do
      user = insert(:user)
      profile = insert(:profile, user: user, username: "googlehost")
      %{user: user, profile: profile}
    end

    test "redirects to Google Calendar's form, prefilled with the meeting",
         %{conn: conn, user: user, profile: profile} do
      meeting =
        confirmed_meeting(
          organizer_user: user,
          title: "Strategy Session",
          start_time: ~U[2026-12-01 09:00:00Z],
          end_time: ~U[2026-12-01 10:00:00Z],
          location_kind: :video,
          attendee_video_url: "https://video.tymeslot.test/room-xyz789",
          description: "Bring your laptop."
        )

      conn = get(conn, ~p"/#{profile.username}/meeting/#{meeting.uid}/google-calendar")

      assert conn.status == 302
      assert get_resp_header(conn, "referrer-policy") == ["no-referrer"]

      params = google_params(conn)
      assert params["action"] == "TEMPLATE"
      assert params["text"] == "Strategy Session"
      assert params["dates"] == "20261201T090000Z/20261201T100000Z"
      assert params["location"] == "https://video.tymeslot.test/room-xyz789"
      assert params["details"] =~ "Bring your laptop."
      # The booker's links let anyone holding them cancel the booking.
      refute conn |> get_resp_header("location") |> List.first() =~ meeting.uid
    end

    test "adds the meeting's current time, so an older email's link follows a reschedule",
         %{conn: conn, user: user, profile: profile} do
      meeting = confirmed_meeting(organizer_user: user)

      meeting
      |> Changeset.change(
        start_time: ~U[2027-01-05 08:00:00Z],
        end_time: ~U[2027-01-05 08:30:00Z]
      )
      |> Repo.update!()

      conn = get(conn, ~p"/#{profile.username}/meeting/#{meeting.uid}/google-calendar")

      assert google_params(conn)["dates"] == "20270105T080000Z/20270105T083000Z"
    end

    test "404s for a request awaiting the host's approval, which the .ics marks tentative",
         %{conn: conn, user: user, profile: profile} do
      meeting = confirmed_meeting(organizer_user: user, status: :awaiting_approval)

      assert get(conn, ~p"/#{profile.username}/meeting/#{meeting.uid}/google-calendar").status ==
               404

      assert get(conn, ~p"/#{profile.username}/meeting/#{meeting.uid}/calendar.ics").status ==
               200
    end

    test "answers a cancelled meeting with a page saying it can't be added",
         %{conn: conn, user: user, profile: profile} do
      meeting = confirmed_meeting(organizer_user: user, status: :cancelled)

      conn = get(conn, ~p"/#{profile.username}/meeting/#{meeting.uid}/google-calendar")

      body = refusal_page(conn, 404)
      assert body =~ @unavailable
      assert body =~ "It may have been cancelled or moved to another time"
    end

    test "writes the refusal in the browser's language",
         %{conn: conn, user: user, profile: profile} do
      meeting = confirmed_meeting(organizer_user: user, status: :cancelled)

      conn =
        conn
        |> put_req_header("accept-language", "de-DE,de;q=0.9")
        |> get(~p"/#{profile.username}/meeting/#{meeting.uid}/google-calendar")

      body = refusal_page(conn, 404)
      assert body =~ ~s(lang="de")
      refute body =~ @unavailable
    end

    test "addresses the visitor in the host's form",
         %{conn: conn, user: user, profile: profile} do
      profile |> Changeset.change(guest_address_form: "informal") |> Repo.update!()
      meeting = confirmed_meeting(organizer_user: user, status: :cancelled)

      conn
      |> put_req_header("accept-language", "de")
      |> get(~p"/#{profile.username}/meeting/#{meeting.uid}/google-calendar")
      |> refusal_page(404)
      |> assert_addressed("Die aktuellen Details findest du", "finden Sie")
    end

    test "404s when the meeting belongs to a different organiser (IDOR guard)",
         %{conn: conn, profile: profile} do
      meeting = confirmed_meeting(organizer_user: insert(:user))

      conn = get(conn, ~p"/#{profile.username}/meeting/#{meeting.uid}/google-calendar")

      assert conn.status == 404
    end

    test "shares the .ics download's per-IP rate limit",
         %{conn: conn, user: user, profile: profile} do
      meeting = confirmed_meeting(organizer_user: user)
      for _i <- 1..60, do: RateLimiter.check(:meeting_ics, "203.0.113.10")

      conn =
        get(
          %{conn | remote_ip: {203, 0, 113, 10}},
          ~p"/#{profile.username}/meeting/#{meeting.uid}/google-calendar"
        )

      body = refusal_page(conn, 429)
      assert body =~ "Too many attempts"
      assert body =~ "Please wait a moment and try again."
    end
  end

  describe "GET /seat/:token/google-calendar" do
    test "redirects to Google Calendar with the participant's own view of the slot", %{conn: conn} do
      meeting =
        insert(:group_meeting,
          organizer_user: insert(:user),
          title: "Pottery Workshop",
          status: :confirmed,
          start_time: ~U[2026-12-01 09:00:00Z],
          end_time: ~U[2026-12-01 10:00:00Z]
        )

      seat = insert(:participant, meeting: meeting, name: "Bea Booker", email: "bea@example.com")

      conn = get(conn, ~p"/seat/#{seat.management_token}/google-calendar")

      assert conn.status == 302
      params = google_params(conn)
      assert params["text"] =~ "Pottery Workshop"
      assert params["dates"] == "20261201T090000Z/20261201T100000Z"
    end

    test "404s for a token naming no seat", %{conn: conn} do
      assert get(conn, ~p"/seat/not-a-real-token/google-calendar").status == 404
    end

    test "answers a seat on a meeting the host cancelled with a page saying why", %{conn: conn} do
      seat = insert(:participant, meeting: group_meeting(status: :cancelled))

      conn = get(conn, ~p"/seat/#{seat.management_token}/google-calendar")

      assert refusal_page(conn, 404) =~ @unavailable
    end

    test "404s for a seat awaiting the host's approval, which the .ics marks tentative",
         %{conn: conn} do
      seat = insert(:participant, meeting: group_meeting(status: :awaiting_approval))

      assert refusal_page(get(conn, ~p"/seat/#{seat.management_token}/google-calendar"), 404) =~
               @unavailable

      assert get(conn, ~p"/seat/#{seat.management_token}/calendar.ics").status == 200
    end

    test "shares the .ics download's per-IP rate limit", %{conn: conn} do
      seat = insert(:participant, meeting: group_meeting(status: :confirmed))
      for _i <- 1..60, do: RateLimiter.check(:meeting_ics, "203.0.113.11")

      conn =
        get(
          %{conn | remote_ip: {203, 0, 113, 11}},
          ~p"/seat/#{seat.management_token}/google-calendar"
        )

      assert refusal_page(conn, 429) =~ "Too many attempts"
    end
  end

  describe "a guest's own entry" do
    setup do
      meeting =
        confirmed_meeting(
          organizer_user: insert(:user),
          title: "Strategy Session",
          attendee_email: "booker@example.com",
          attendee_message: "Between us",
          meeting_url: "https://video.tymeslot.test/room",
          attendee_video_url: "https://video.tymeslot.test/booker-only",
          organizer_video_url: "https://video.tymeslot.test/host-only"
        )

      {:ok, [guest]} = Guests.create_for_meeting(meeting.id, ["greg@example.com"])
      %{meeting: meeting, guest: guest}
    end

    test "downloads under the RSVP token, with nothing of the booker's or the host's own",
         %{conn: conn, meeting: meeting, guest: guest} do
      conn = get(conn, ~p"/guest/#{guest.rsvp_token}/calendar.ics")

      ics = conn |> response(200) |> String.replace("\r\n ", "")
      assert conn |> get_resp_header("content-type") |> List.first() =~ "text/calendar"

      assert get_resp_header(conn, "content-disposition") ==
               [~s(attachment; filename="meeting.ics")]

      assert ics =~ "UID:#{meeting.calendar_uid}@"
      assert ics =~ "Strategy Session"
      assert ics =~ "https://video.tymeslot.test/room"

      for private <- [
            meeting.uid,
            guest.rsvp_token,
            "booker@example.com",
            "Between us",
            "booker-only",
            "host-only"
          ] do
        refute ics =~ private
      end
    end

    test "opens in Google Calendar with the guests' join link", %{conn: conn, guest: guest} do
      conn = get(conn, ~p"/guest/#{guest.rsvp_token}/google-calendar")

      assert conn.status == 302
      assert get_resp_header(conn, "referrer-policy") == ["no-referrer"]

      params = google_params(conn)
      assert params["text"] == "Strategy Session"
      assert params["location"] == "https://video.tymeslot.test/room"
      refute params["details"] =~ "Between us"
    end

    test "is refused once they decline, and offered again when they answer yes",
         %{conn: conn, guest: guest} do
      {:ok, _declined} = Guests.record_rsvp(guest.rsvp_token, :declined)
      assert_guest_refused(conn, guest)

      {:ok, _accepted} = Guests.record_rsvp(guest.rsvp_token, :accepted)
      assert get(conn, ~p"/guest/#{guest.rsvp_token}/calendar.ics").status == 200
    end

    test "is refused while the meeting is off or its time is open",
         %{conn: conn, meeting: meeting, guest: guest} do
      for changes <- [
            [status: :cancelled],
            [status: :awaiting_approval],
            [status: :confirmed, reschedule_requested_at: DateTime.utc_now(:second)]
          ] do
        meeting |> Changeset.change(changes) |> Repo.update!()
        assert_guest_refused(conn, guest)
      end
    end

    test "is refused in the form its host addresses guests in",
         %{conn: conn, meeting: meeting, guest: guest} do
      insert(:profile, user: meeting.organizer_user, guest_address_form: "informal")
      {:ok, _declined} = Guests.record_rsvp(guest.rsvp_token, :declined)

      assert_refused_informally(conn, ~p"/guest/#{guest.rsvp_token}/google-calendar")
    end

    test "is refused for a token naming no guest", %{conn: conn} do
      assert_guest_refused(conn, %{rsvp_token: "not-a-real-token"})
    end

    test "shares the other downloads' per-IP rate limit", %{conn: conn, guest: guest} do
      for _i <- 1..60, do: RateLimiter.check(:meeting_ics, "203.0.113.12")
      conn = %{conn | remote_ip: {203, 0, 113, 12}}

      assert refusal_page(get(conn, ~p"/guest/#{guest.rsvp_token}/calendar.ics"), 429) =~
               "Too many attempts"

      assert refusal_page(get(conn, ~p"/guest/#{guest.rsvp_token}/google-calendar"), 429) =~
               "Too many attempts"
    end

    test "is the seat's of the participant who brought them, until that seat is given up",
         %{conn: conn} do
      meeting = group_meeting(status: :confirmed)
      seat = insert(:participant, meeting: meeting, email: "bea@example.com")
      {:ok, [guest]} = Guests.create_for_participant(meeting.id, seat.id, ["g@example.com"])

      ics =
        conn
        |> get(~p"/guest/#{guest.rsvp_token}/calendar.ics")
        |> response(200)
        |> String.replace("\r\n ", "")

      assert ics =~ "UID:#{ParticipantSchema.calendar_uid(seat)}@"
      refute ics =~ "bea@example.com"
      refute ics =~ seat.management_token
      refute ics =~ meeting.uid

      seat
      |> Changeset.change(cancelled_at: DateTime.utc_now(:second))
      |> Repo.update!()

      assert_guest_refused(conn, guest)
    end
  end

  defp assert_refused_informally(conn, path) do
    conn
    |> put_req_header("accept-language", "de")
    |> get(path)
    |> refusal_page(404)
    |> assert_addressed("Die aktuellen Details findest du", "finden Sie")
  end

  defp assert_guest_refused(conn, guest) do
    for path <- [
          ~p"/guest/#{guest.rsvp_token}/calendar.ics",
          ~p"/guest/#{guest.rsvp_token}/google-calendar"
        ] do
      assert refusal_page(get(conn, path), 404) =~ @unavailable
    end
  end

  defp group_meeting(attrs) do
    start_time = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.truncate(:second)

    insert(
      :group_meeting,
      Keyword.merge(
        [
          organizer_user: insert(:user),
          start_time: start_time,
          end_time: DateTime.add(start_time, 3600)
        ],
        attrs
      )
    )
  end
end
