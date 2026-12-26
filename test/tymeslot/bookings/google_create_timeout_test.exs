defmodule Tymeslot.Bookings.GoogleCreateTimeoutTest do
  @moduledoc """
  A booking's Google event create whose answer is lost: Google writes the
  event, but Tymeslot never learns of it and retries. Google refuses the retry
  with a 409, since the calendar has the event's id already. The retry must
  link the booking to the event the lost attempt wrote, and the host must not
  be told that it failed.

  Google is simulated over the HTTP client. It keeps the events it is sent, a
  deleted one as a cancelled event that still holds its id, and refuses a
  create under an id it holds. The timeout is simulated where it happens: the
  fake stores the event and then answers with the `Req.TransportError` a
  receive timeout produces.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Bookings.Orchestrator
  alias Tymeslot.Integrations.Calendar.Google.CalendarAPI
  alias Tymeslot.Integrations.Calendar.Google.ConferenceData
  alias Tymeslot.Integrations.Calendar.Google.Provider
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!

  setup do
    TestMocks.setup_calendar_mocks()
    TestMocks.setup_email_mocks()

    %{user: user} = create_always_bookable_profile()

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "google",
        oauth_scope: "https://www.googleapis.com/auth/calendar",
        access_token_encrypted: Encryption.encrypt("google-access-token"),
        refresh_token_encrypted: Encryption.encrypt("google-refresh-token"),
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
        default_booking_calendar_id: "organiser@example.com"
      )

    meeting_type =
      insert(:meeting_type, user: user, name: "Consultation", duration_minutes: 30)

    # Booked against the stubbed calendar, so only the calendar job reaches
    # the simulated Google.
    meeting = book(user, meeting_type)

    with_scoped_config(:tymeslot,
      calendar_module: Operations,
      google_calendar_api_module: CalendarAPI
    )

    %{meeting: meeting, integration: integration, google: start_fake_google()}
  end

  test "a create whose answer was lost links the booking to its event on retry", %{
    meeting: meeting,
    google: google
  } do
    lose_next_create_answer(google)
    refute run_job(meeting, "create", 1) == :ok
    assert [lost] = live_events(google)

    assert :ok = run_job(meeting, "create", 5)

    assert [event] = live_events(google)
    assert event["id"] == lost["id"]
    assert recorded_id(meeting) == lost["id"]
    refute_host_told()
  end

  test "a meeting moved while the answer was lost has its one event moved", %{
    meeting: meeting,
    google: google
  } do
    lose_next_create_answer(google)
    refute run_job(meeting, "create", 1) == :ok
    moved_start = move_an_hour(meeting)

    assert :ok = run_job(meeting, "create", 2)

    assert [event] = live_events(google)
    assert starts_at(event) == moved_start
  end

  test "an event deleted in Google before the retry is created again, under one new id", %{
    meeting: meeting,
    google: google
  } do
    lose_next_create_answer(google)
    refute run_job(meeting, "create", 1) == :ok
    assert [first] = live_events(google)
    delete_in_google(google, first["id"])
    Agent.update(google, &%{&1 | revives: true})

    # The answer to the create under the new id is lost as well.
    lose_next_create_answer(google)
    refute run_job(meeting, "create", 2) == :ok
    assert :ok = run_job(meeting, "create", 3)

    assert [second] = live_events(google)
    assert second["id"] != first["id"]
    assert second["id"] =~ ~r/\A[a-v0-9]{5,1024}\z/
    assert recorded_id(meeting) == second["id"]
    refute_host_told()
  end

  test "an update that finds its event deleted in Google creates it anew each time", %{
    meeting: meeting,
    google: google
  } do
    assert :ok = run_job(meeting, "create", 1)
    assert [first] = live_events(google)

    delete_in_google(google, first["id"])
    assert :ok = run_job(meeting, "update", 1)
    assert [second] = live_events(google)
    assert recorded_id(meeting) == second["id"]

    delete_in_google(google, second["id"])
    assert :ok = run_job(meeting, "update", 1)
    assert [third] = live_events(google)
    assert recorded_id(meeting) == third["id"]

    assert third["id"] not in [first["id"], second["id"]]

    # The event no longer has the id its UID stands for, and Google is sent
    # the one it has.
    moved_start = move_an_hour(meeting)
    assert :ok = run_job(meeting, "update", 1)
    assert [event] = live_events(google)
    assert event["id"] == third["id"]
    assert starts_at(event) == moved_start
  end

  test "Google chooses the id when both of Tymeslot's belong to deleted events", %{
    meeting: meeting,
    google: google
  } do
    for attempt <- 1..2 do
      lose_next_create_answer(google)
      refute run_job(meeting, "create", attempt) == :ok
      assert [event] = live_events(google)
      delete_in_google(google, event["id"])
    end

    assert :ok = run_job(meeting, "create", 3)
    assert [%{"id" => "google-chosen-" <> _rest = id}] = live_events(google)
    assert recorded_id(meeting) == id
  end

  describe "a booking cancelled after the create of its second event lost its answer" do
    setup %{meeting: meeting, integration: integration, google: google} do
      lose_next_create_answer(google)
      refute run_job(meeting, "create", 1) == :ok
      assert [first] = live_events(google)
      delete_in_google(google, first["id"])

      lose_next_create_answer(google)
      refute run_job(meeting, "create", 2) == :ok
      assert [second] = live_events(google)
      assert second["id"] != first["id"]

      # The calendar is recorded when a booking is made against a real one.
      MeetingSchema
      |> Repo.get!(meeting.id)
      |> Changeset.change(
        status: :cancelled,
        calendar_integration_id: integration.id,
        calendar_path: "organiser@example.com"
      )
      |> Repo.update!()

      %{first: first, second: second}
    end

    test "leaves no event behind", %{meeting: meeting, google: google} do
      assert :ok = run_job(meeting, "delete", 1)
      assert live_events(google) == []
    end

    test "leaves none when the host has restored the first one either", ctx do
      Agent.update(ctx.google, &put_in(&1.events[ctx.first["id"]]["status"], "confirmed"))

      assert :ok = run_job(ctx.meeting, "delete", 1)
      assert live_events(ctx.google) == []
    end

    test "is deleted again when Google fails to delete either of them", ctx do
      for id <- [ctx.second["id"], ctx.first["id"]] do
        Agent.update(ctx.google, &%{&1 | undeletable: id})
        refute run_job(ctx.meeting, "delete", 1) == :ok
        assert [%{"id" => left}] = live_events(ctx.google)
        assert left == ctx.second["id"]
      end

      Agent.update(ctx.google, &%{&1 | undeletable: nil})
      assert :ok = run_job(ctx.meeting, "delete", 2)
      assert live_events(ctx.google) == []
    end
  end

  test "a Meet asked for with the lost create is kept, not asked for again", %{
    integration: integration,
    google: google
  } do
    first = keyed_event(ConferenceData.booking_create_request())
    second = keyed_event(ConferenceData.booking_create_request())

    lose_next_create_answer(google)
    assert {:error, :network_error} = Provider.create_event(integration, first)
    assert {:ok, created} = Provider.create_event(integration, second)

    assert [event] = live_events(google)
    assert created.provider_event_id == event["id"]

    assert get_in(event, ["conferenceData", "createRequest", "requestId"]) ==
             first.conference_data.createRequest.requestId
  end

  test "a create without a key does not take over the event holding its id", %{
    integration: integration,
    google: google
  } do
    event = Map.delete(keyed_event(nil), :creation_key)

    assert {:ok, _created} = Provider.create_event(integration, event)

    assert {:error, :refused} =
             Provider.create_event(integration, %{event | summary: "Something else"})

    assert [%{"summary" => "Consultation"}] = live_events(google)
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
        meeting_type_id: meeting_type.id
      }
    }

    assert {:ok, booked} = Orchestrator.submit_booking(params, organizer_user_id: user.id)
    booked
  end

  defp keyed_event(conference_data) do
    start_time = DateTime.add(DateTime.utc_now(:second), 86_400, :second)

    %{
      uid: "4f1c2a3b-0000-4000-8000-1234567890ab",
      creation_key: "1:4f1c2a3b-0000-4000-8000-1234567890ab",
      summary: "Consultation",
      start_time: start_time,
      end_time: DateTime.add(start_time, 1800, :second),
      timezone: "Etc/UTC",
      conference_data: conference_data
    }
  end

  defp move_an_hour(meeting) do
    moved_start = DateTime.add(meeting.start_time, 3600, :second)

    MeetingSchema
    |> Repo.get!(meeting.id)
    |> Changeset.change(
      start_time: moved_start,
      end_time: DateTime.add(meeting.end_time, 3600, :second)
    )
    |> Repo.update!()

    moved_start
  end

  defp run_job(meeting, action, attempt) do
    perform_job(CalendarEventWorker, %{"meeting_id" => meeting.id, "action" => action},
      attempt: attempt
    )
  end

  defp recorded_id(meeting), do: Repo.get!(MeetingSchema, meeting.id).provider_event_id

  defp refute_host_told,
    do: refute_enqueued(worker: EmailWorker, args: %{"action" => "send_calendar_sync_error"})

  defp starts_at(event) do
    {:ok, start, _offset} = DateTime.from_iso8601(event["start"]["dateTime"])
    DateTime.truncate(start, :second)
  end

  defp start_fake_google do
    {:ok, google} =
      Agent.start_link(fn ->
        %{events: %{}, lose_next: false, revives: false, undeletable: nil}
      end)

    stub(Tymeslot.HTTPClientMock, :request, fn method, url, body, _headers, _opts ->
      sent = if is_binary(body) and body != "", do: Jason.decode!(body), else: %{}
      id = url |> URI.parse() |> Map.fetch!(:path) |> String.split("/") |> List.last()
      Agent.get_and_update(google, &answer(&1, method, id, sent))
    end)

    google
  end

  defp answer(state, :post, _path_id, sent) do
    id = sent["id"] || "google-chosen-#{map_size(state.events)}"

    cond do
      is_map_key(state.events, id) ->
        {error(409, "The requested identifier already exists."), state}

      state.lose_next ->
        {{:error, %Req.TransportError{reason: :timeout}},
         %{put_event(state, id, sent) | lose_next: false}}

      true ->
        state = put_event(state, id, sent)
        {ok(state.events[id]), state}
    end
  end

  # The calendar bookings are written to is the account's only one.
  defp answer(state, :get, "calendarList", _sent) do
    calendar = %{"id" => "organiser@example.com", "primary" => true, "accessRole" => "owner"}
    {ok(%{"items" => [calendar]}), state}
  end

  # A deleted event can still be read. Whether a write brings it back is not
  # documented, so a test says which.
  defp answer(state, :get, id, _sent) do
    case state.events[id] do
      nil -> {error(404, "Not Found"), state}
      event -> {ok(event), state}
    end
  end

  defp answer(%{revives: revives?} = state, :put, id, sent) do
    case state.events[id] do
      %{"status" => status} = event when status == "confirmed" or revives? ->
        # Google leaves the conference alone on a write that does not carry one.
        kept = Map.take(event, ["conferenceData"])
        assert sent["id"] in [nil, id]
        state = put_event(state, id, Map.merge(kept, sent))
        {ok(state.events[id]), state}

      _missing ->
        {error(404, "Not Found"), state}
    end
  end

  defp answer(%{undeletable: id} = state, :delete, id, _sent),
    do: {error(503, "Backend Error"), state}

  defp answer(state, :delete, id, _sent) do
    case state.events[id] do
      nil ->
        {error(404, "Not Found"), state}

      %{"status" => "cancelled"} ->
        {error(410, "Resource has been deleted"), state}

      _live ->
        {{:ok, %Req.Response{status: 204, body: ""}},
         put_in(state.events[id]["status"], "cancelled")}
    end
  end

  defp put_event(state, id, sent) do
    google_made = %{
      "id" => id,
      "iCalUID" => "#{id}@google.com",
      "start" => with_offset(sent["start"]),
      "end" => with_offset(sent["end"])
    }

    put_in(state.events[id], Map.merge(sent, google_made))
  end

  # Google answers a time with its offset in the zone it was sent with.
  defp with_offset(%{"dateTime" => local, "timeZone" => zone} = time) do
    datetime = local |> NaiveDateTime.from_iso8601!() |> DateTime.from_naive!(zone)
    %{time | "dateTime" => DateTime.to_iso8601(datetime)}
  end

  defp ok(event), do: {:ok, %Req.Response{status: 200, body: Jason.encode!(event)}}

  defp error(status, message) do
    body = Jason.encode!(%{"error" => %{"code" => status, "message" => message}})
    {:ok, %Req.Response{status: status, body: body}}
  end

  defp lose_next_create_answer(google), do: Agent.update(google, &%{&1 | lose_next: true})

  defp delete_in_google(google, id),
    do: Agent.update(google, &put_in(&1.events[id]["status"], "cancelled"))

  defp live_events(google) do
    google
    |> Agent.get(& &1.events)
    |> Map.values()
    |> Enum.reject(&(&1["status"] == "cancelled"))
  end
end
