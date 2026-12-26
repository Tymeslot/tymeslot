defmodule Tymeslot.Workers.TeamsCreateTimeoutTest do
  @moduledoc """
  A booking's Teams meeting whose create loses its answer: Microsoft Graph
  writes the event that carries the meeting, but the response arrives after
  Tymeslot stopped waiting, so the job never learns the event's id and
  retries. The retry must end up with the event the lost attempt wrote rather
  than leave a second meeting in the host's calendar.

  Graph is simulated over the HTTP client. It keeps the events it is sent and
  answers a create carrying a `transactionId` it has seen with the event that
  id first wrote, deleted or not: Microsoft does not document what it does for
  a deleted one, and that is the answer that can go wrong. If Graph does answer
  so, a retry after the organiser deleted the meeting the lost attempt wrote
  gives the booking that deleted meeting.

  A booking moved before the retry is the other limit: it gets a meeting at its
  new time, and the one the lost attempt wrote stays in the host's calendar at
  the old time, linked to nothing.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :video
  @moduletag :integration

  import Mox
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.VideoRoomWorker

  setup :verify_on_exit!

  setup do
    user = insert(:user)
    insert(:profile, user: user)

    video =
      insert(:video_integration,
        user: user,
        name: "Teams",
        provider: "teams",
        base_url: nil,
        api_key_encrypted: nil,
        access_token_encrypted: Encryption.encrypt("graph-access-token"),
        refresh_token_encrypted: Encryption.encrypt("graph-refresh-token"),
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
        oauth_scope: "https://graph.microsoft.com/Calendars.ReadWrite offline_access"
      )

    start_time = DateTime.utc_now() |> DateTime.add(2, :day) |> DateTime.truncate(:second)

    meeting =
      insert(:meeting,
        organizer_user_id: user.id,
        organizer_email: user.email,
        video_integration_id: video.id,
        start_time: start_time,
        end_time: DateTime.add(start_time, 45, :minute),
        duration: 45
      )

    stub(Tymeslot.TeamsOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

    stub(Tymeslot.CalendarMock, :get_booking_integration_info, fn _meeting ->
      {:error, :no_integration}
    end)

    %{meeting: meeting, graph: start_fake_graph()}
  end

  test "a create whose answer was lost leaves one meeting, which the booking carries", %{
    meeting: meeting,
    graph: graph
  } do
    lose_next_create_answer(graph)

    refute create_room(meeting) == :ok
    assert [lost] = live_events(graph)
    assert reload(meeting).video_room_id == nil

    assert :ok = create_room(meeting)

    assert [_only] = live_events(graph)
    assert reload(meeting).video_room_id == lost["id"]
    assert reload(meeting).meeting_url == lost["onlineMeeting"]["joinUrl"]
  end

  # The first meeting is not found again: it stays at the old time.
  test "a booking moved while the answer was lost gets a meeting at its new time", %{
    meeting: meeting,
    graph: graph
  } do
    lose_next_create_answer(graph)
    refute create_room(meeting) == :ok
    assert [lost] = live_events(graph)

    moved_start = DateTime.add(meeting.start_time, 1, :hour)

    change!(meeting, start_time: moved_start, end_time: DateTime.add(meeting.end_time, 1, :hour))

    assert :ok = create_room(meeting)

    assert event(graph, reload(meeting).video_room_id)["start"]["dateTime"] ==
             DateTime.to_iso8601(moved_start)

    assert [^lost] = Enum.filter(live_events(graph), &(&1["id"] == lost["id"]))
    assert lost["start"]["dateTime"] == DateTime.to_iso8601(meeting.start_time)
  end

  test "a meeting deleted in Outlook is made anew, not answered with the deleted one", %{
    meeting: meeting,
    graph: graph
  } do
    assert :ok = create_room(meeting)
    first = reload(meeting).video_room_id

    delete_in_outlook(graph, first)
    assert :ok = Meetings.forget_video_room(reload(meeting))

    assert :ok = create_room(meeting)

    assert [second] = live_events(graph)
    assert reload(meeting).video_room_id == second["id"]
  end

  test "a booking rescheduled off Teams and back gets a new meeting", %{
    meeting: meeting,
    graph: graph
  } do
    assert :ok = create_room(meeting)
    detached = reload(meeting)
    delete_in_outlook(graph, detached.video_room_id)

    # What the two reschedules leave of the first room: nothing but the
    # revision they advanced.
    change!(detached,
      video_room_id: nil,
      meeting_url: nil,
      video_room_enabled: false,
      video_room_created_at: nil,
      ical_sequence: detached.ical_sequence + 2
    )

    assert :ok = create_room(meeting)

    assert [second] = live_events(graph)
    assert reload(meeting).video_room_id == second["id"]
  end

  test "an account that could not host Teams meetings gets one once it can", %{
    meeting: meeting,
    graph: graph
  } do
    host_teams(graph, false)
    refute create_room(meeting) == :ok
    assert live_events(graph) == []

    # Still not: the replayed answer is of an event already removed.
    refute create_room(meeting) == :ok
    assert live_events(graph) == []
    assert reload(meeting).video_room_id == nil

    host_teams(graph, true)
    assert :ok = create_room(meeting)

    assert [event] = live_events(graph)
    assert reload(meeting).video_room_id == event["id"]
    assert reload(meeting).meeting_url == event["onlineMeeting"]["joinUrl"]
  end

  # Each call is a job of its own, as when the recovery scan takes over from
  # the booking's job.
  defp create_room(meeting), do: perform_job(VideoRoomWorker, %{"meeting_id" => meeting.id})

  defp reload(meeting), do: Repo.get!(MeetingSchema, meeting.id)

  defp change!(meeting, changes),
    do: meeting |> reload() |> Changeset.change(changes) |> Repo.update!()

  # The fake's state: every event Graph holds, deleted ones included, whether
  # the next create's answer is to be lost, and whether the account can host
  # Teams meetings.
  defp start_fake_graph do
    {:ok, graph} =
      Agent.start_link(fn -> %{events: %{}, lose_next: false, hosts_teams: true} end)

    stub(Tymeslot.HTTPClientMock, :request, fn method, url, body, _headers, _opts ->
      sent = if is_binary(body) and body != "", do: Jason.decode!(body), else: %{}
      id = url |> URI.parse() |> Map.fetch!(:path) |> String.split("/") |> List.last()
      Agent.get_and_update(graph, &answer(&1, method, id, sent))
    end)

    graph
  end

  defp answer(state, :post, "events", sent) do
    event = replayed(state, sent["transactionId"]) || new_event(state, sent)

    reply =
      if state.lose_next,
        do: {:error, %Req.TransportError{reason: :timeout}},
        else: {:ok, %Req.Response{status: 201, body: Jason.encode!(event)}}

    {reply, %{put_in(state.events[event["id"]], event) | lose_next: false}}
  end

  defp answer(state, :delete, id, _sent) do
    case state.events[id] do
      %{"deleted" => true} ->
        {{:ok,
          %Req.Response{
            status: 404,
            body: Jason.encode!(%{"error" => %{"code" => "ErrorItemNotFound"}})
          }}, state}

      %{} ->
        {{:ok, %Req.Response{status: 204, body: ""}}, put_deleted(state, id)}
    end
  end

  defp replayed(_state, nil), do: nil

  defp replayed(state, transaction_id) do
    state.events |> Map.values() |> Enum.find(&(&1["transactionId"] == transaction_id))
  end

  defp new_event(state, sent) do
    id = "AAMk-event-#{map_size(state.events) + 1}"

    online_meeting =
      if state.hosts_teams,
        do: %{"joinUrl" => "https://teams.microsoft.com/l/meetup-join/#{id}"}

    Map.merge(sent, %{"id" => id, "onlineMeeting" => online_meeting})
  end

  defp put_deleted(state, id), do: put_in(state.events[id]["deleted"], true)

  defp lose_next_create_answer(graph), do: Agent.update(graph, &%{&1 | lose_next: true})
  defp host_teams(graph, hosts?), do: Agent.update(graph, &%{&1 | hosts_teams: hosts?})
  defp delete_in_outlook(graph, id), do: Agent.update(graph, &put_deleted(&1, id))

  defp live_events(graph) do
    graph
    |> Agent.get(& &1.events)
    |> Map.values()
    |> Enum.reject(& &1["deleted"])
  end

  defp event(graph, id), do: Agent.get(graph, & &1.events[id])
end
