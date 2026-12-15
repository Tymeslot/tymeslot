defmodule Tymeslot.Bookings.TeamsOutlookBookingTest do
  @moduledoc """
  A booking whose Outlook calendar and Microsoft Teams integration are the
  same Microsoft account, from the public booking through both jobs it sets
  off: the calendar job that writes the booking's Outlook event, and the video
  job that makes the Teams meeting.

  A Teams meeting is itself an Outlook event, so the meeting belongs on the
  booking's own event; a second event carrying it is the duplicate #145
  reported. The two jobs run on separate queues and either can go first, so
  both orders are walked here, through the real Outlook calendar client and
  Teams provider with only Microsoft Graph (HTTP) mocked.

  The event is also written only once, with the meeting already on it, rather
  than again to switch the meeting on and again to add its link. Graph mails an
  event's attendees on every write, so the guest is not one: the link reaches
  them in Tymeslot's own confirmation.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :calendar
  @moduletag :video
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Bookings.Orchestrator
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPI
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.{CalendarEventWorker, VideoRoomWorker}

  setup :verify_on_exit!

  @account_id "entra-oid-organiser"
  @calendar_id "AAMk-calendar"
  @booking_event "AAMk-booking-event"
  @graph "https://graph.microsoft.com/v1.0"

  setup do
    TestMocks.setup_calendar_mocks()
    TestMocks.setup_email_mocks()

    %{user: user} = create_always_bookable_profile()

    insert(:calendar_integration,
      user: user,
      provider: "outlook",
      provider_account_id: @account_id,
      oauth_scope: "https://graph.microsoft.com/Calendars.ReadWrite offline_access",
      access_token_encrypted: Encryption.encrypt("graph-access-token"),
      refresh_token_encrypted: Encryption.encrypt("graph-refresh-token"),
      token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
      default_booking_calendar_id: @calendar_id
    )

    teams =
      insert(:video_integration,
        user: user,
        name: "Teams",
        provider: "teams",
        base_url: nil,
        api_key_encrypted: nil,
        access_token_encrypted: Encryption.encrypt("graph-access-token"),
        refresh_token_encrypted: Encryption.encrypt("graph-refresh-token"),
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
        oauth_scope: "https://graph.microsoft.com/Calendars.ReadWrite offline_access",
        provider_account_id: @account_id
      )

    meeting_type =
      insert(:meeting_type,
        user: user,
        name: "Teams Consultation",
        duration_minutes: 30,
        is_active: true,
        allow_video: true,
        video_integration_id: teams.id
      )

    stub(Tymeslot.TeamsOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

    %{user: user, meeting: book(user, meeting_type)}
  end

  test "calendar job first: the meeting is switched on for the booking's event", %{
    meeting: meeting
  } do
    use_runtime_calendar()
    report_graph_requests()

    run_calendar_jobs()
    assert :ok = run_video_job(meeting)
    run_calendar_jobs()

    assert_one_event_carrying_the_meeting(meeting)
  end

  test "video job first: it waits for the booking's event rather than writing its own", %{
    meeting: meeting
  } do
    use_runtime_calendar()
    report_graph_requests()

    assert :ok = run_video_job(meeting)
    assert graph_requests() == []

    run_calendar_jobs()
    assert :ok = run_video_job(meeting)
    run_calendar_jobs()

    assert_one_event_carrying_the_meeting(meeting)
  end

  # The guest is not on the Outlook event, so nothing but this email brings
  # them the link.
  test "the guest's confirmation waits for the meeting and carries its link", %{
    meeting: meeting
  } do
    use_runtime_calendar()
    report_graph_requests()
    with_scoped_config(:tymeslot, email_service_module: Tymeslot.Emails.EmailService)

    assert :ok = run_video_job(meeting)
    Oban.drain_queue(queue: :emails)
    assert emails_to_guest() == []

    run_calendar_jobs()
    assert :ok = run_video_job(meeting)
    Oban.drain_queue(queue: :emails)

    assert [confirmation] = emails_to_guest()
    assert confirmation.text_body =~ join_url()
  end

  defp emails_to_guest(found \\ []) do
    receive do
      {:email, %{to: [{_name, "ada@example.com"}]} = email} -> emails_to_guest([email | found])
      {:email, _to_host} -> emails_to_guest(found)
    after
      0 -> Enum.reverse(found)
    end
  end

  defp assert_one_event_carrying_the_meeting(meeting) do
    requests = graph_requests()

    # One write in all: the calendar job creating the booking's event with
    # the Teams meeting on it. A POST to /me/events would be the Teams
    # meeting's own event.
    assert [{:post, post_url, created}] =
             for({method, _url, _body} = req <- requests, method != :get, do: req)

    assert post_url == "#{@graph}/me/calendars/#{@calendar_id}/events"
    assert created["isOnlineMeeting"] == true
    refute Map.has_key?(created, "attendees")
    assert created["body"]["content"] =~ "ada@example.com"

    updated = Repo.get!(MeetingSchema, meeting.id)
    assert updated.provider_event_id == @booking_event
    assert updated.video_room_id == @booking_event
    assert updated.meeting_url == join_url()
    assert updated.uid == meeting.uid
  end

  defp book(user, meeting_type) do
    params = %{
      form_data: %{"name" => "Ada Attendee", "email" => "ada@example.com", "message" => ""},
      meeting_params: %{
        date: Date.add(Date.utc_today(), 2),
        time: "14:00",
        duration: "30min",
        user_timezone: "Europe/London",
        organizer_user_id: user.id,
        meeting_type_id: meeting_type.id,
        with_video_room: true
      }
    }

    assert {:ok, booked} = Orchestrator.submit_booking(params, organizer_user_id: user.id)

    assert_enqueued(worker: VideoRoomWorker, args: %{"meeting_id" => booked.id})

    assert_enqueued(
      worker: CalendarEventWorker,
      args: %{"meeting_id" => booked.id, "action" => "create"}
    )

    booked
  end

  defp run_video_job(meeting),
    do: perform_job(VideoRoomWorker, %{"meeting_id" => meeting.id, "announce" => true})

  defp run_calendar_jobs do
    assert %{failure: 0, discard: 0} = Oban.drain_queue(queue: :calendar_events)
  end

  # Graph answers every request, reporting it to the test, and keeps the
  # events it is given, so a read sees what the writes before it left. A
  # created event is the booking's; any other request addresses an existing
  # event by the id at the end of its path. An event carries the Teams
  # meeting once it is switched on.
  defp report_graph_requests do
    test_pid = self()
    {:ok, events} = Agent.start_link(fn -> %{} end)

    stub(Tymeslot.HTTPClientMock, :request, fn method, url, body, _headers, _opts ->
      sent = if is_binary(body) and body != "", do: Jason.decode!(body), else: %{}
      send(test_pid, {:graph, method, url, sent})

      id = if method == :post, do: @booking_event, else: url |> String.split("/") |> List.last()

      event =
        Agent.get_and_update(events, fn stored ->
          event =
            stored
            |> Map.get(id, %{})
            |> Map.merge(sent)
            |> Map.merge(%{"id" => id, "iCalUId" => "ical-#{id}"})

          event = Map.merge(event, online_meeting(event))
          {event, Map.put(stored, id, event)}
        end)

      {:ok,
       %Req.Response{
         status: if(method == :post, do: 201, else: 200),
         body: Jason.encode!(event)
       }}
    end)
  end

  defp online_meeting(%{"isOnlineMeeting" => true}),
    do: %{"onlineMeeting" => %{"joinUrl" => join_url()}}

  defp online_meeting(_sent), do: %{}

  defp join_url, do: "https://teams.microsoft.com/l/meetup-join/19%3ameeting_booking"

  defp graph_requests do
    receive do
      {:graph, method, url, body} -> [{method, url, body} | graph_requests()]
    after
      0 -> []
    end
  end

  defp use_runtime_calendar do
    with_scoped_config(:tymeslot,
      calendar_module: Operations,
      outlook_calendar_api_module: CalendarAPI
    )
  end
end
