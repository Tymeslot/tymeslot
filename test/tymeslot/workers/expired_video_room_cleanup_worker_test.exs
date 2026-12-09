defmodule Tymeslot.Workers.ExpiredVideoRoomCleanupWorkerTest do
  @moduledoc """
  Drives the daily scan that deletes the video rooms of meetings that ended
  more than the retention period ago, for providers whose rooms otherwise stay
  on the organiser's server.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :video

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.MeetingTestHelpers

  alias Oban.Cron.Expression
  alias Tymeslot.CalendarGrid
  alias Tymeslot.CalendarGrid.EventCreation
  alias Tymeslot.CalendarGrid.EventVideoRoomQueries
  alias Tymeslot.CalendarGrid.EventVideoRoomSchema
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Infrastructure.ObanCron
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Repo
  alias Tymeslot.Workers.ExpiredVideoRoomCleanupWorker
  alias Tymeslot.Workers.VideoSyncWorker

  @day 86_400

  setup :verify_on_exit!

  # The provider read runs for real, behind the `:calendar_module` seam the
  # domain reaches it through.
  setup do
    stub(Tymeslot.CalendarMock, :fetch_event, &Operations.fetch_event/2)
    :ok
  end

  setup do
    with_scoped_config(:tymeslot, :video_room_retention_days, 7)
    %{user: create_user_with_profile().user}
  end

  # Every test in this module gives its Talk integration a server of its own,
  # so no test's calls reach another test's per-host circuit breaker.

  test "deletes a Talk room once its meeting ended more than the retention period ago", %{
    user: user
  } do
    due = insert_ended(user, 8, "nextcloud_talk", "due00001")

    assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})

    assert_delete_enqueued(due)
  end

  test "keeps a Talk room whose meeting ended within the retention period", %{user: user} do
    recent = insert_ended(user, 6, "nextcloud_talk", "recent01")

    assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})

    refute_delete_enqueued(recent)
  end

  test "honours a configured retention period", %{user: user} do
    with_scoped_config(:tymeslot, :video_room_retention_days, 3)
    due = insert_ended(user, 4, "nextcloud_talk", "due00002")

    assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})

    assert_delete_enqueued(due)
  end

  test "leaves the rooms of providers that need no clean-up", %{user: user} do
    zoom = insert_ended(user, 8, "zoom", "86360699337")

    assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})

    refute_delete_enqueued(zoom)
  end

  test "ignores a meeting whose room is already gone", %{user: user} do
    cleaned = insert_ended(user, 8, "nextcloud_talk", nil)

    assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})

    refute_delete_enqueued(cleaned)
  end

  test "gives up on a room still out of reach a month after it fell due", %{user: user} do
    stale = insert_ended(user, 40, "nextcloud_talk", "stale001")

    assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})

    refute_delete_enqueued(stale)
  end

  # The orphaned room scan owns released meetings, so the two scans never both
  # queue the same room.
  test "leaves cancelled and expired meetings to the orphaned room scan", %{user: user} do
    cancelled = insert_ended(user, 8, "nextcloud_talk", "cancel01", status: :cancelled)
    expired = insert_ended(user, 9, "nextcloud_talk", "expire01", status: :expired)

    assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})

    refute_delete_enqueued(cancelled)
    refute_delete_enqueued(expired)
  end

  test "deletes a room its own healthy integration can still reach", %{user: user} do
    integration =
      insert(:talk_video_integration, user: user, base_url: "https://healthy.example.com")

    due =
      insert_ended(user, 8, "nextcloud_talk", "healthy1", video_integration_id: integration.id)

    assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})

    assert_delete_enqueued(due)
  end

  # The provider refuses locally while the integration awaits reconnection, so
  # queueing its rooms would only log a refusal every night for a month.
  test "skips rooms whose integration is waiting to be reconnected", %{user: user} do
    integration =
      insert(:talk_video_integration,
        user: user,
        base_url: "https://flagged.example.com",
        needs_reauth: true
      )

    flagged =
      insert_ended(user, 8, "nextcloud_talk", "flagged1", video_integration_id: integration.id)

    assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})

    refute_delete_enqueued(flagged)
  end

  # The disconnect worker is already deleting this integration's rooms, and
  # every delete queued here would be refused against a row about to go.
  test "skips rooms whose integration is being disconnected", %{user: user} do
    integration =
      insert(:talk_video_integration,
        user: user,
        base_url: "https://leaving.example.com",
        deleted_at: DateTime.utc_now(:second)
      )

    leaving =
      insert_ended(user, 8, "nextcloud_talk", "leaving1", video_integration_id: integration.id)

    assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})

    refute_delete_enqueued(leaving)
  end

  test "a deleted conversation is cleared and not queued again the next night", %{user: user} do
    host = "journey.example.com"
    integration = insert(:talk_video_integration, user: user, base_url: "https://" <> host)

    due =
      insert_ended(user, 8, "nextcloud_talk", "journey1", video_integration_id: integration.id)

    expect(HTTPClientMock, :request, fn :delete, url, _body, _headers, _opts ->
      assert url == "https://#{host}/ocs/v2.php/apps/spreed/api/v4/room/journey1"
      {:ok, %Req.Response{status: 200, body: ocs(nil)}}
    end)

    assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :video_rooms)

    assert Repo.reload!(due).video_room_id == nil

    assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})
    refute_enqueued(worker: VideoSyncWorker)
  end

  describe "rooms made for calendar grid events" do
    # A grid event lives only in the organiser's calendar, so no meeting holds
    # its conversation: the grid records it when the event is created.
    test "a conversation made with a grid event is deleted once the event is past retention", %{
      user: user
    } do
      host = "grid-journey.example.com"
      talk = insert(:talk_video_integration, user: user, base_url: "https://" <> host)

      calendar =
        insert(:calendar_integration,
          user: user,
          provider: "caldav",
          base_url: "https://dav-journey.example.com",
          calendar_paths: ["/calendars/organiser/work/"],
          is_active: true
        )

      # Plays the organiser's Nextcloud server: no conversation exists until
      # one is created, and every delete it receives reaches the test.
      test = self()
      rooms_url = "https://#{host}/ocs/v2.php/apps/spreed/api/v4/room"

      stub(HTTPClientMock, :request, fn
        :get, _url, _body, _headers, _opts ->
          {:ok, %Req.Response{status: 200, body: ocs([])}}

        :post, ^rooms_url, _body, _headers, _opts ->
          {:ok, %Req.Response{status: 201, body: ocs(%{"token" => "grid0001"})}}

        :delete, url, _body, _headers, _opts ->
          send(test, {:deleted, url})
          {:ok, %Req.Response{status: 200, body: ocs(nil)}}
      end)

      # A CalDAV server keeps the uid the event was written under.
      expect(Tymeslot.CalendarMock, :create_event, fn event_data, _context ->
        {:ok, CreatedEvent.new(event_data.uid)}
      end)

      start_at = DateTime.add(DateTime.utc_now(:second), -8 * @day - 3600, :second)
      end_at = DateTime.add(start_at, 1800, :second)

      assert {:ok, %{uid: uid, video_room_id: "grid0001"}} =
               EventCreation.run_create_event(%{
                 creating: %{
                   title: "Planning",
                   integration_id: calendar.id,
                   calendar_id: "primary",
                   attendees: [],
                   video_integration_id: talk.id
                 },
                 user_id: user.id,
                 start_at: start_at,
                 end_at: end_at
               })

      assert [%EventVideoRoomSchema{id: room_id, room_id: "grid0001"}] =
               Repo.all(EventVideoRoomSchema)

      # The grid caches the event it created, and the calendar still has it
      # at its original, long past time.
      insert(:provider_calendar_event,
        calendar_integration: calendar,
        uid: uid,
        start_at: start_at,
        end_at: end_at
      )

      assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})
      assert_enqueued(worker: VideoSyncWorker, args: event_room_delete_args(room_id))

      refute_received {:deleted, _url}

      # Before deleting, the job asks the CalDAV server itself, which confirms
      # the event is still at its long past time.
      expect(HTTPClientMock, :get, fn url, _headers, _opts ->
        send(test, {:dav_get, url})
        {:ok, %Req.Response{status: 200, body: ical_event(uid, start_at, end_at)}}
      end)

      assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :video_rooms)

      dav_url = "https://dav-journey.example.com/calendars/organiser/work/#{uid}.ics"
      assert_received {:dav_get, ^dav_url}
      assert_received {:deleted, url}
      assert url == rooms_url <> "/grid0001"
      assert Repo.get(EventVideoRoomSchema, room_id) == nil

      assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})
      refute_enqueued(worker: VideoSyncWorker)
    end

    # Moved in a calendar client: the grid's record still holds the old time,
    # but the calendar cache has the new one.
    test "keeps a grid event's conversation when the calendar has moved the event later", %{
      user: user
    } do
      room =
        insert_event_room(
          user,
          insert(:talk_video_integration, user: user, base_url: "https://grid-moved.example.com"),
          8
        )

      {:ok, loaded} = CalendarGrid.get_event_video_room(room.id)
      new_start = DateTime.add(DateTime.utc_now(:second), @day, :second)

      insert(:provider_calendar_event,
        calendar_integration: loaded.calendar_integration,
        uid: room.event_uid,
        start_at: new_start,
        end_at: DateTime.add(new_start, 1800, :second)
      )

      assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})

      refute_enqueued(worker: VideoSyncWorker, args: event_room_delete_args(room.id))
      assert Repo.reload!(room).ends_at == DateTime.add(new_start, 1800, :second)
    end

    test "deletes a grid event's conversation whose event is gone from a synced calendar", %{
      user: user
    } do
      room =
        insert_event_room(
          user,
          insert(:talk_video_integration, user: user, base_url: "https://grid-gone.example.com"),
          8
        )

      assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})

      assert_enqueued(worker: VideoSyncWorker, args: event_room_delete_args(room.id))
    end

    # As for meetings: disconnected without deleting its rooms, the
    # integration's rooms stay reachable through a reconnected one.
    test "deletes a grid event's conversation whose integration link is gone", %{user: user} do
      talk =
        insert(:talk_video_integration, user: user, base_url: "https://grid-unlinked.example.com")

      room = insert_event_room(user, talk, 8)
      Repo.delete!(talk)

      assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})

      assert_enqueued(worker: VideoSyncWorker, args: event_room_delete_args(room.id))
    end

    test "keeps a grid event's conversation within the retention period", %{user: user} do
      room =
        insert_event_room(
          user,
          insert(:talk_video_integration,
            user: user,
            base_url: "https://grid-recent.example.com"
          ),
          6
        )

      assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})

      refute_enqueued(worker: VideoSyncWorker, args: event_room_delete_args(room.id))
    end

    test "gives up on a grid event's conversation a month after it fell due", %{user: user} do
      room =
        insert_event_room(
          user,
          insert(:talk_video_integration, user: user, base_url: "https://grid-stale.example.com"),
          40
        )

      assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})

      refute_enqueued(worker: VideoSyncWorker, args: event_room_delete_args(room.id))
    end

    test "never deletes the conversation of a series with no end", %{user: user} do
      talk =
        insert(:talk_video_integration, user: user, base_url: "https://grid-series.example.com")

      room = insert_event_room(user, talk, 8, ends_at: nil)

      assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})

      refute_enqueued(worker: VideoSyncWorker, args: event_room_delete_args(room.id))
    end

    test "skips a grid event's conversation whose integration is waiting to be reconnected", %{
      user: user
    } do
      talk =
        insert(:talk_video_integration,
          user: user,
          base_url: "https://grid-flagged.example.com",
          needs_reauth: true
        )

      room = insert_event_room(user, talk, 8)

      assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})

      refute_enqueued(worker: VideoSyncWorker, args: event_room_delete_args(room.id))
    end

    test "skips a grid event's conversation whose integration is being disconnected", %{
      user: user
    } do
      talk =
        insert(:talk_video_integration,
          user: user,
          base_url: "https://grid-leaving.example.com",
          deleted_at: DateTime.utc_now(:second)
        )

      room = insert_event_room(user, talk, 8)

      assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})

      refute_enqueued(worker: VideoSyncWorker, args: event_room_delete_args(room.id))
    end
  end

  # The cron service is off in test, so a typo in the schedule or the module
  # name would otherwise ship silently and leave every conversation in place.
  test "is scheduled in the shared crontab with a schedule Oban can parse" do
    assert {schedule, ExpiredVideoRoomCleanupWorker} =
             List.keyfind(ObanCron.base_crontab(), ExpiredVideoRoomCleanupWorker, 1)

    assert {:ok, _expression} = Expression.parse(schedule)
  end

  defp assert_delete_enqueued(meeting),
    do: assert_enqueued(worker: VideoSyncWorker, args: delete_args(meeting))

  defp refute_delete_enqueued(meeting),
    do: refute_enqueued(worker: VideoSyncWorker, args: delete_args(meeting))

  defp delete_args(meeting), do: %{"meeting_id" => meeting.id, "action" => "delete"}

  defp ical_event(uid, start_at, end_at) do
    stamp = &Calendar.strftime(&1, "%Y%m%dT%H%M%SZ")

    Enum.join(
      [
        "BEGIN:VCALENDAR",
        "VERSION:2.0",
        "PRODID:-//Tymeslot//EN",
        "BEGIN:VEVENT",
        "UID:#{uid}",
        "DTSTAMP:#{stamp.(DateTime.utc_now())}",
        "DTSTART:#{stamp.(start_at)}",
        "DTEND:#{stamp.(end_at)}",
        "SUMMARY:Planning",
        "END:VEVENT",
        "END:VCALENDAR",
        ""
      ],
      "\r\n"
    )
  end

  defp event_room_delete_args(room_id), do: %{"event_room_id" => room_id, "action" => "expire"}

  defp insert_event_room(user, integration, ended_days_ago, attrs \\ []) do
    ends_at = DateTime.add(DateTime.utc_now(:second), -ended_days_ago * @day, :second)

    {:ok, room} =
      EventVideoRoomQueries.insert(
        Map.merge(
          %{
            user_id: user.id,
            video_integration_id: integration.id,
            provider: "nextcloud_talk",
            # Synced since the room fell due, so an event absent from it is
            # known to be gone: only the case under test keeps the room.
            calendar_integration_id:
              insert(:calendar_integration,
                user: user,
                last_external_sync_at: DateTime.utc_now(:second)
              ).id,
            event_uid: "grid-" <> Integer.to_string(System.unique_integer([:positive])),
            room_id: "room" <> Integer.to_string(ended_days_ago),
            lobby_opens_at: DateTime.add(ends_at, -1800, :second),
            ends_at: ends_at
          },
          Map.new(attrs)
        )
      )

    room
  end

  defp insert_ended(user, ended_days_ago, provider, room_id, attrs \\ []) do
    insert_meeting_for_user(
      user,
      Map.merge(
        %{
          start_offset: -(ended_days_ago * @day) - 1800,
          duration: 1800,
          video_provider: provider,
          video_room_id: room_id
        },
        Map.new(attrs)
      )
    )
  end

  defp ocs(data), do: Jason.encode!(%{"ocs" => %{"meta" => %{"status" => "ok"}, "data" => data}})
end
