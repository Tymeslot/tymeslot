defmodule Tymeslot.Workers.VideoSyncMovedTeamsEventTest do
  @moduledoc """
  A booking whose Teams meeting is an event of its own, which Graph no longer
  knows by the id Tymeslot has: Graph gives an event another id when its
  owner moves it to another calendar. It is looked for by its iCalendar UID,
  and only one that is nowhere is replaced.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :video
  @moduletag :integration

  import Mox
  import Tymeslot.MeetingTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.CalendarMock
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Meetings.VideoRoomRelease
  alias Tymeslot.Meetings.VideoRooms
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.TeamsOAuthHelperMock
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.VideoRoomWorker
  alias Tymeslot.Workers.VideoSyncWorker

  @graph "https://graph.microsoft.com/v1.0"
  @link "https://teams.microsoft.com/l/meetup-join/19%3ameeting"

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()
    TestMocks.stub_no_calendar_events()
    stub(TeamsOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

    %{user: user} = create_user_with_profile()
    integration = insert_teams_integration(user)

    meeting =
      insert_meeting_for_user(user, %{
        video_integration_id: integration.id,
        video_provider: "teams",
        video_room_id: "old-id",
        video_room_ical_uid: "uid-1",
        video_room_enabled: true,
        video_room_created_at: DateTime.add(DateTime.utc_now(:second), -1, :day),
        meeting_url: @link,
        location: @link
      })

    %{user: user, integration: integration, meeting: meeting}
  end

  test "an event moved to another calendar is found there and moved to the new time",
       %{meeting: meeting} do
    graph(%{"cal-1" => [], "cal-2" => [%{"id" => "new/id", "isCancelled" => false}]})

    assert :ok = sync(meeting, "update")

    assert_received {:write, :patch, "/me/events/old-id", _body}
    assert_received {:write, :patch, "/me/calendars/cal-2/events/new%2Fid", body}
    assert Jason.decode!(body)["start"]["dateTime"] == DateTime.to_iso8601(meeting.start_time)

    assert Repo.reload!(meeting).meeting_url == @link
    refute_enqueued(worker: VideoRoomWorker)
    assert host_jobs() == []
  end

  test "an event in no calendar, or cancelled by its owner, is replaced", %{meeting: meeting} do
    graph(%{"cal-1" => [%{"id" => "x", "isCancelled" => true}], "cal-2" => []})

    assert :ok = sync(meeting, "update")

    refute Repo.reload!(meeting).video_room_id
    assert_enqueued(worker: VideoRoomWorker, args: %{"meeting_id" => meeting.id})
  end

  test "a search Graph cannot answer is tried again, and replaces nothing", %{meeting: meeting} do
    graph(%{"cal-1" => [], "cal-2" => 503})

    assert {:error, :server_error} = sync(meeting, "update")

    assert Repo.reload!(meeting).video_room_id == "old-id"
    refute_enqueued(worker: VideoRoomWorker)
    assert host_jobs() == []
  end

  test "a shared calendar that refuses to be read leaves the host to look", %{meeting: meeting} do
    graph(%{"cal-1" => [], "shared" => 403})

    assert :ok = sync(meeting, "update")

    assert Repo.reload!(meeting).video_room_id == "old-id"
    refute_enqueued(worker: VideoRoomWorker)
    assert [_asked] = host_jobs()
  end

  test "a room made before its UID was kept leaves the host to look", %{meeting: meeting} do
    meeting |> Changeset.change(video_room_ical_uid: nil) |> Repo.update!()
    graph(%{})

    assert :ok = sync(meeting, "update")

    assert Repo.reload!(meeting).video_room_id == "old-id"
    refute_enqueued(worker: VideoRoomWorker)
    assert [_asked] = host_jobs()
  end

  test "a cancelled booking's moved event is deleted where it is", %{meeting: meeting} do
    graph(%{"cal-1" => [%{"id" => "new-id", "isCancelled" => false}]})

    assert :ok = sync(meeting, "delete")

    assert_received {:write, :delete, "/me/calendars/cal-1/events/new-id", _body}
    refute Repo.reload!(meeting).video_room_id
  end

  test "so is one a booking has let go of", %{meeting: meeting} do
    graph(%{"cal-1" => [%{"id" => "new-id", "isCancelled" => false}]})

    assert :ok = VideoRoomRelease.detach(meeting)
    assert %{video_room_ical_uid: nil, video_room_id: nil} = Repo.reload!(meeting)
    assert %{success: 1} = Oban.drain_queue(queue: :video_rooms)

    assert_received {:write, :delete, "/me/calendars/cal-1/events/new-id", _body}
  end

  test "a new room keeps the UID of its event", %{user: user, integration: integration} do
    meeting =
      insert_meeting_for_user(user, %{
        video_integration_id: integration.id,
        start_offset: 200_000
      })

    stub(CalendarMock, :get_booking_integration_info, fn _meeting -> {:error, :not_found} end)

    expect(HTTPClientMock, :request, fn :post, @graph <> "/me/events", _body, _headers, _opts ->
      json(201, %{
        "id" => "made",
        "iCalUId" => "uid-made",
        "onlineMeeting" => %{"joinUrl" => @link}
      })
    end)

    assert {:ok, _attached} = VideoRooms.add_video_room_to_meeting(meeting.id)

    assert %{video_room_id: "made", video_room_ical_uid: "uid-made"} = Repo.reload!(meeting)
  end

  # A Graph that knows no event as "old-id". `calendars` maps each calendar to
  # the events it answers a search for the UID with, or the status it fails
  # with; "shared" is somebody else's.
  defp graph(calendars) do
    test_pid = self()

    stub(HTTPClientMock, :request, fn method, @graph <> path, body, _headers, _opts ->
      uri = URI.parse(path)

      case {method, String.split(uri.path, "/", trim: true)} do
        {:get, ["me", "calendars"]} ->
          json(200, %{"value" => Enum.map(Map.keys(calendars), &calendar/1)})

        {:get, ["me", "calendars", id, "events"]} ->
          assert URI.decode_query(uri.query)["$filter"] == "iCalUId eq 'uid-1'"
          answer(calendars[id])

        {write, segments} ->
          send(test_pid, {:write, write, uri.path, body})
          if List.last(segments) == "old-id", do: json(404, %{}), else: json(200, %{})
      end
    end)
  end

  defp calendar("shared"), do: calendar("shared", "pat@example.com", false)
  defp calendar(id), do: calendar(id, "host@example.com", id == "cal-1")

  defp calendar(id, owner, default?) do
    %{
      "id" => id,
      "canEdit" => true,
      "isDefaultCalendar" => default?,
      "owner" => %{"name" => owner, "address" => owner}
    }
  end

  defp answer(events) when is_list(events), do: json(200, %{"value" => events})
  defp answer(403), do: json(403, %{"error" => %{"code" => "ErrorAccessDenied"}})
  defp answer(status), do: json(status, %{})

  defp json(status, body), do: {:ok, %Req.Response{status: status, body: Jason.encode!(body)}}

  defp sync(meeting, action),
    do: perform_job(VideoSyncWorker, %{"meeting_id" => meeting.id, "action" => action})

  defp host_jobs,
    do: all_enqueued(worker: EmailWorker, args: %{"action" => "send_video_room_out_of_reach"})

  defp insert_teams_integration(user) do
    insert(:video_integration,
      user: user,
      name: "Teams",
      provider: "teams",
      base_url: nil,
      api_key_encrypted: nil,
      access_token_encrypted: Encryption.encrypt("access-token"),
      refresh_token_encrypted: Encryption.encrypt("refresh-token"),
      token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
      oauth_scope: "https://graph.microsoft.com/Calendars.ReadWrite offline_access",
      provider_account_id: "entra-oid-1"
    )
  end
end
