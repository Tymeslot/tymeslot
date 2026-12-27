defmodule Tymeslot.Bookings.OutlookSharedCalendarJourneyTest do
  @moduledoc """
  A booking made into a calendar someone else shares with the host's
  Microsoft 365 account, from the offer to the cancellation.

  Graph lists a calendar shared with or delegated to the account in the
  account's own mailbox, under an id of its own there, and serves it at
  `/me/calendars/{id}` once `Calendars.ReadWrite.Shared` is granted. So every
  read and write of the journey must address that id under `/me`, never the
  owner's mailbox under `/users/`, and never the account's default calendar.

  The shared calendar is reached either through a meeting type that names
  it, or as the calendar chosen for bookings, which takes those of a meeting
  type naming no calendar.

  Graph is simulated over the HTTP client, with the real Outlook calendar API
  and runtime in front of it, so each request URL shows which calendar was
  addressed.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Availability.Cache
  alias Tymeslot.Availability.Offer
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.Bookings.Orchestrator
  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPI
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.TestMocks

  setup :verify_on_exit!

  @timezone "Etc/UTC"
  @own_calendar "AAMk-own-default"
  @shared_calendar "AAMk-shared-alex"

  setup do
    TestMocks.setup_calendar_mocks()
    TestMocks.setup_email_mocks()

    %{user: user, profile: profile} = create_always_bookable_profile(timezone: @timezone)

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "outlook",
        provider_account_email: "host@example.com",
        oauth_scope:
          "https://graph.microsoft.com/Calendars.ReadWrite " <>
            "https://graph.microsoft.com/Calendars.ReadWrite.Shared offline_access",
        access_token_encrypted: Encryption.encrypt("graph-access-token"),
        refresh_token_encrypted: Encryption.encrypt("graph-refresh-token"),
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
        default_booking_calendar_id: @own_calendar,
        calendar_list: [
          %{"id" => @own_calendar, "name" => "Calendar", "primary" => true, "selected" => false},
          %{
            "id" => @shared_calendar,
            "name" => "Calendar",
            "selected" => true,
            "owner_name" => "Alex Smith",
            "owner_address" => "alex@example.com"
          }
        ]
      )

    meeting_type =
      insert(:meeting_type,
        user: user,
        name: "Consultation",
        duration_minutes: 30,
        calendar_integration_id: integration.id,
        target_calendar_id: @shared_calendar
      )

    date = Date.add(Date.utc_today(), 5)

    with_scoped_config(:tymeslot,
      calendar_module: Operations,
      outlook_calendar_api_module: CalendarAPI
    )

    graph = start_fake_graph(busy: [busy_event(date, ~T[10:00:00], ~T[10:30:00])])

    %{user: user, profile: profile, meeting_type: meeting_type, date: date, graph: graph}
  end

  test "books, moves and cancels in the shared calendar, under the account's own mailbox",
       context do
    %{user: user, date: date, graph: graph} = context

    # Alex's busy time is read from Alex's calendar and keeps its slot off
    # the offer.
    offered = slots(context)
    assert "2:00 PM" in offered
    refute "10:00 AM" in offered
    assert Enum.any?(requests(graph), &read_of?(&1, @shared_calendar))

    meeting = book(context, "14:00")
    assert meeting.calendar_path == @shared_calendar

    assert %{success: 1, failure: 0} = drain_calendar_jobs()
    assert {:post, created_url} = last_write(graph)
    assert path(created_url) == "/v1.0/me/calendars/#{@shared_calendar}/events"

    assert "AAMk-event-" <> _n = event_id = Repo.get!(MeetingSchema, meeting.id).provider_event_id

    assert {:ok, _moved} =
             Reschedule.execute(
               meeting.uid,
               %{
                 date: Date.to_iso8601(date),
                 time: "3:00 PM",
                 duration: "30min",
                 user_timezone: @timezone
               },
               user.id
             )

    assert %{failure: 0} = drain_calendar_jobs()
    assert {:patch, updated_url} = last_write(graph)
    assert path(updated_url) == "/v1.0/me/calendars/#{@shared_calendar}/events/#{event_id}"

    assert {:ok, _cancelled} = Cancel.execute(Repo.get!(MeetingSchema, meeting.id))

    assert %{failure: 0} = drain_calendar_jobs()
    assert {:delete, deleted_url} = last_write(graph)
    assert path(deleted_url) == "/v1.0/me/calendars/#{@shared_calendar}/events/#{event_id}"

    assert Enum.reject(requests(graph), &(&1 |> elem(1) |> path() |> own_mailbox?())) == []
  end

  # Graph mails an event's attendees on every write, from the mailbox behind
  # the calendar, and Tymeslot sends the guest its own emails. The body says
  # nothing about attendees rather than sending none: an empty list would mail
  # a cancellation to a guest an older event still lists.
  test "the guest is named in the event but never made its attendee", context do
    %{user: user, date: date, graph: graph} = context
    meeting = book(context, "14:00")
    assert %{success: 1, failure: 0} = drain_calendar_jobs()

    assert {:ok, _moved} =
             Reschedule.execute(
               meeting.uid,
               %{
                 date: Date.to_iso8601(date),
                 time: "3:00 PM",
                 duration: "30min",
                 user_timezone: @timezone
               },
               user.id
             )

    assert %{failure: 0} = drain_calendar_jobs()

    assert [{:post, created}, {:patch, moved}] = written_bodies(graph)
    assert moved["start"] != created["start"]

    for body <- [created, moved] do
      refute Map.has_key?(body, "attendees")
      assert body["body"]["content"] =~ "Ada Attendee <ada@example.com>"
    end
  end

  test "a booking on a time busy in the shared calendar is refused", context do
    assert {:error, :slot_taken} = submit(context, "10:00")
    assert Enum.any?(requests(context.graph), &read_of?(&1, @shared_calendar))
    assert {:ok, _meeting} = submit(context, "14:00")
  end

  test "a meeting type naming no calendar books into the calendar chosen for bookings",
       context do
    %{user: user, graph: graph, meeting_type: %{calendar_integration_id: integration_id}} =
      context

    untargeted = insert(:meeting_type, user: user, name: "Intro", duration_minutes: 30)

    assert {:ok, _updated} =
             Calendar.set_default_booking_calendar(user.id, integration_id, @shared_calendar)

    meeting = book(%{context | meeting_type: untargeted}, "14:00")
    assert meeting.calendar_integration_id == integration_id
    assert meeting.calendar_path == @shared_calendar

    assert %{success: 1, failure: 0} = drain_calendar_jobs()
    assert {:post, created_url} = last_write(graph)
    assert path(created_url) == "/v1.0/me/calendars/#{@shared_calendar}/events"
  end

  defp slots(%{profile: profile, meeting_type: meeting_type, date: date}) do
    Cache.invalidate_for_user(profile.user_id)

    {:ok, slots} =
      Offer.slots_for_date(
        %{profile: profile, user_timezone: @timezone, meeting_type: meeting_type},
        Date.to_iso8601(date),
        30
      )

    slots
  end

  defp book(context, time) do
    assert {:ok, meeting} = submit(context, time)
    meeting
  end

  defp submit(%{user: user, meeting_type: meeting_type, profile: profile, date: date}, time) do
    Cache.invalidate_for_user(profile.user_id)

    Orchestrator.submit_booking(
      %{
        form_data: %{"name" => "Ada Attendee", "email" => "ada@example.com", "message" => ""},
        meeting_params: %{
          date: date,
          time: time,
          duration: "30min",
          user_timezone: @timezone,
          organizer_user_id: user.id,
          meeting_type_id: meeting_type.id
        }
      },
      organizer_user_id: user.id
    )
  end

  defp drain_calendar_jobs, do: Oban.drain_queue(queue: :calendar_events)

  # Graph as the account's mailbox serves it: the shared calendar's view holds
  # `busy`, and events written are kept so that they can be patched and
  # deleted. Every request is recorded in order, and the body of every write.
  defp start_fake_graph(busy: busy) do
    {:ok, graph} =
      Agent.start_link(fn -> %{busy: busy, events: %{}, requests: [], bodies: []} end)

    stub(Tymeslot.HTTPClientMock, :request, fn method, url, body, _headers, _opts ->
      sent = if is_binary(body) and body != "", do: Jason.decode!(body), else: %{}

      Agent.get_and_update(graph, fn state ->
        bodies = if sent == %{}, do: [], else: [{method, sent}]

        state = %{
          state
          | requests: state.requests ++ [{method, url}],
            bodies: state.bodies ++ bodies
        }

        answer(state, method, path(url), sent)
      end)
    end)

    graph
  end

  defp answer(state, :get, path, _sent) do
    case last_segment(path) do
      "calendarView" ->
        events = if String.contains?(path, @shared_calendar), do: state.busy, else: []
        {ok(200, %{"value" => events}), state}

      list when list in ["calendars", "events"] ->
        {ok(200, %{"value" => []}), state}

      id ->
        case state.events[id] do
          nil -> {not_found(), state}
          event -> {ok(200, event), state}
        end
    end
  end

  defp answer(state, :post, _path, sent) do
    id = "AAMk-event-#{map_size(state.events) + 1}"
    event = Map.merge(sent, %{"id" => id, "iCalUId" => "ical-#{id}"})
    {ok(201, event), put_in(state.events[id], event)}
  end

  defp answer(state, :patch, path, sent) do
    id = last_segment(path)

    case state.events[id] do
      nil ->
        {not_found(), state}

      event ->
        updated = Map.merge(event, sent)
        {ok(200, updated), put_in(state.events[id], updated)}
    end
  end

  defp answer(state, :delete, path, _sent) do
    {{:ok, %Req.Response{status: 204, body: ""}},
     %{state | events: Map.delete(state.events, last_segment(path))}}
  end

  defp ok(status, body), do: {:ok, %Req.Response{status: status, body: Jason.encode!(body)}}

  defp not_found do
    {:ok,
     %Req.Response{
       status: 404,
       body: Jason.encode!(%{"error" => %{"code" => "ErrorItemNotFound"}})
     }}
  end

  defp busy_event(date, from, to) do
    %{
      "id" => "AAMk-alex-busy",
      "subject" => "Alex: dentist",
      "start" => %{"dateTime" => "#{date}T#{from}", "timeZone" => "UTC"},
      "end" => %{"dateTime" => "#{date}T#{to}", "timeZone" => "UTC"},
      "showAs" => "busy"
    }
  end

  defp requests(graph), do: Agent.get(graph, & &1.requests)

  defp written_bodies(graph), do: Agent.get(graph, & &1.bodies)

  defp last_write(graph) do
    graph
    |> requests()
    |> Enum.reject(fn {method, _url} -> method == :get end)
    |> List.last()
  end

  defp read_of?({:get, url}, calendar_id),
    do: path(url) =~ "/me/calendars/#{calendar_id}/calendarView"

  defp read_of?(_request, _calendar_id), do: false

  defp own_mailbox?(path),
    do: String.starts_with?(path, "/v1.0/me/") and not String.contains?(path, @own_calendar)

  defp path(url), do: URI.parse(url).path

  defp last_segment(path), do: path |> String.split("/") |> List.last()
end
