defmodule Tymeslot.Bookings.AdHocPlaceAndRoomTest do
  @moduledoc """
  A meeting the host creates with both a place and a video room, as Quick Add
  offers them, from `CreateAdHoc` through the calendar, video and email jobs
  it sets off: the place stays the location everywhere, and the room is
  linked beside it.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :calendar
  @moduletag :video
  @moduletag :integration

  import Mox
  import Tymeslot.Factory
  import Tymeslot.Test.GoogleMeetBooking

  alias Tymeslot.Bookings.CreateAdHoc
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Test.GoogleMeetFake

  setup :verify_on_exit!

  @address "Head office (Main St 1, Berlin)"

  setup do
    %{user: user, meet: meet} = meet_host()
    calendar = Repo.get_by!(CalendarIntegrationSchema, user_id: user.id)
    venue = insert(:venue, user: user, name: "Head office", description: "Main St 1\nBerlin")
    start = DateTime.utc_now() |> DateTime.add(2, :day) |> DateTime.truncate(:second)

    params = %{
      title: "Planning",
      start_time: start,
      end_time: DateTime.add(start, 1, :hour),
      attendee_name: "Ada Attendee",
      attendee_email: "ada@example.com",
      organizer_user_id: user.id,
      calendar_integration_id: calendar.id,
      calendar_path: GoogleMeetFake.calendar_id()
    }

    use_runtime_calendar()
    use_real_emails()
    GoogleMeetFake.start()

    %{user: user, meet: meet, venue: venue, params: params}
  end

  # A room made apart from the event: attaching it rewrites the event.
  test "a saved venue survives a room made separately from the event", ctx do
    jitsi =
      insert(:video_integration,
        user: ctx.user,
        provider: "jitsi",
        base_url: "https://jitsi.example.com",
        api_key_encrypted: nil,
        client_secret_encrypted: nil,
        client_id_encrypted: nil
      )

    meeting = create(ctx, {:venue, ctx.venue.id}, jitsi)

    assert meeting.meeting_url =~ "https://jitsi.example.com/"
    assert [{:post, _created}, {:put, _rewritten}] = event_writes = event_writes()
    assert_place_kept(meeting, event_writes, @address)
  end

  test "a place typed in survives a Meet made with the event", ctx do
    meeting = create(ctx, {:custom, "Room 4.12"}, ctx.meet)

    assert meeting.meeting_url == GoogleMeetFake.meet_url()
    assert [{:post, _created}] = event_writes = event_writes()
    assert_place_kept(meeting, event_writes, "Room 4.12")
  end

  defp create(ctx, location, video) do
    params = Map.merge(ctx.params, %{location: location, video_integration_id: video.id})
    assert {:ok, created} = CreateAdHoc.execute(params)

    run_calendar_jobs()
    run_video_jobs(created)
    run_calendar_jobs()
    assert %{failure: 0, discard: 0} = Oban.drain_queue(queue: :emails)

    Repo.get!(MeetingSchema, created.id)
  end

  defp event_writes do
    for {method, %URI{host: "www.googleapis.com"}, body} <- GoogleMeetFake.requests(),
        method != :get,
        do: {method, body}
  end

  defp assert_place_kept(meeting, event_writes, place) do
    assert meeting.location == place

    written_locations = for {_method, body} <- event_writes, uniq: true, do: body["location"]
    assert written_locations == [place]

    assert [confirmation] =
             for(
               {:email, email} <- received_emails(),
               {_name, "ada@example.com"} <- email.to,
               do: email
             )

    assert confirmation.text_body =~ place
    assert confirmation.text_body =~ meeting.meeting_url

    assert [ics] =
             for(%{filename: name} = file <- confirmation.attachments, name =~ ".ics", do: file)

    # Folded lines are joined, and the commas RFC 5545 escapes read plainly.
    content = ics.data |> String.replace(~r/\r\n[ \t]/, "") |> String.replace("\\,", ",")
    assert content =~ "LOCATION;LANGUAGE=en:#{place}\r\n"
    assert content =~ meeting.meeting_url
  end
end
