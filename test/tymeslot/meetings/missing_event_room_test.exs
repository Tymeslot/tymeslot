defmodule Tymeslot.Meetings.MissingEventRoomTest do
  @moduledoc """
  The Outlook event of a booking is no longer at the id Tymeslot has when the
  booking next moves. A host who deleted it has the booking written a new one,
  and where its Teams meeting was that event the booking gets a meeting on the
  new one in place of the link that is dead. A host who moved it to another
  calendar, where Graph gives it another id, keeps the event and its link.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :meetings
  @moduletag :integration

  import Mox
  import Tymeslot.Factory
  import Tymeslot.MeetingTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Meetings.CalendarEventSync
  alias Tymeslot.Repo
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.VideoRoomWorker

  setup :verify_on_exit!

  @account_id "entra-oid-organiser"
  @old_event "AAMk-deleted-event"
  @new_event "AAMk-new-event"
  @moved_event "AAMk-moved-event"
  @uid "040000008200E00074C5B7101A82E008"
  @old_link "https://teams.microsoft.com/l/meetup-join/deleted"

  setup do
    %{user: user} = create_user_with_profile()

    video =
      insert(:video_integration,
        user: user,
        provider: "teams",
        oauth_scope: "https://graph.microsoft.com/Calendars.ReadWrite offline_access",
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
        provider_account_id: @account_id
      )

    calendar =
      insert(:calendar_integration,
        user: user,
        provider: "outlook",
        provider_account_id: @account_id
      )

    meeting =
      insert_meeting_for_user(user, %{
        calendar_integration_id: calendar.id,
        calendar_path: "primary",
        provider_event_id: @old_event,
        provider_event_ical_uid: @uid,
        video_integration_id: video.id,
        video_provider: "teams",
        video_room_id: @old_event,
        video_room_enabled: true,
        video_room_created_at: DateTime.add(DateTime.utc_now(:second), -1, :day),
        meeting_url: @old_link,
        location: @old_link,
        organizer_video_url: @old_link,
        attendee_video_url: @old_link
      })

    stub(Tymeslot.CalendarMock, :get_booking_integration_info, fn _meeting ->
      {:ok, %{integration_id: calendar.id, calendar_path: "primary"}}
    end)

    stub(Tymeslot.CalendarMock, :update_event, fn @old_event, _data, _meeting ->
      {:error, :not_found}
    end)

    stub(Tymeslot.TeamsOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

    # Graph knows no event by the old id, and no calendar has one with its UID.
    stub(OutlookCalendarAPIMock, :get_event, fn _integration, @old_event ->
      {:error, :not_found, "ErrorItemNotFound"}
    end)

    stub(OutlookCalendarAPIMock, :list_calendars, fn _integration ->
      {:ok, [%{"id" => "own-default", "canEdit" => true}]}
    end)

    stub(OutlookCalendarAPIMock, :find_events_by_ical_uid, fn _integration, @uid -> {:ok, []} end)

    %{meeting: meeting, calendar: calendar}
  end

  test "the booking gets a meeting on its new event, and its people the link", ctx do
    expect_new_event()
    assert :ok = CalendarEventSync.update(ctx.meeting.id, 1)

    refute_received {:written, @old_link}

    assert %{
             provider_event_id: @new_event,
             video_room_id: nil,
             meeting_url: nil,
             location: nil,
             attendee_video_url: nil
           } = Repo.reload!(ctx.meeting)

    new_link = "https://teams.microsoft.com/l/meetup-join/new"

    stub(Tymeslot.HTTPClientMock, :request, fn method, url, _body, _headers, _opts ->
      assert url =~ "/me/events/" <> @new_event

      meeting = if method == :patch, do: %{"onlineMeeting" => %{"joinUrl" => new_link}}, else: %{}

      {:ok, %Req.Response{status: 200, body: Jason.encode!(Map.put(meeting, "id", @new_event))}}
    end)

    assert [job] = all_enqueued(worker: VideoRoomWorker)
    assert :ok = perform_job(VideoRoomWorker, job.args)

    assert %{video_room_id: @new_event, meeting_url: ^new_link} = Repo.reload!(ctx.meeting)

    assert_enqueued(
      worker: EmailWorker,
      args: %{
        "action" => "send_video_link_emails",
        "meeting_id" => ctx.meeting.id,
        "replaces_earlier" => true
      }
    )
  end

  test "a booking whose integration was disconnected only drops the dead link", ctx do
    ctx.meeting |> Changeset.change(video_integration_id: nil) |> Repo.update!()
    expect_new_event()

    assert :ok = CalendarEventSync.update(ctx.meeting.id, 1)

    assert %{provider_event_id: @new_event, video_room_id: nil, meeting_url: nil} =
             Repo.reload!(ctx.meeting)

    refute_enqueued(worker: VideoRoomWorker)
  end

  test "a room of its own outlives the event", ctx do
    ctx.meeting |> Changeset.change(video_room_id: "AAMk-own-room") |> Repo.update!()
    expect_new_event()

    assert :ok = CalendarEventSync.update(ctx.meeting.id, 1)

    assert_received {:written, @old_link}

    assert %{
             provider_event_id: @new_event,
             video_room_id: "AAMk-own-room",
             meeting_url: @old_link
           } =
             Repo.reload!(ctx.meeting)

    refute_enqueued(worker: VideoRoomWorker)
  end

  test "nothing changes when the new room cannot be queued, for the retry to start over", ctx do
    JobRefusal.refuse_inserts(JobRefusal.worker(VideoRoomWorker), :queue_unavailable)
    expect_new_event()

    expect(Tymeslot.CalendarMock, :delete_event, fn @new_event, _meeting, _opts -> :ok end)

    assert {:error, :replacement_not_queued} = CalendarEventSync.update(ctx.meeting.id, 1)

    assert %{provider_event_id: @old_event, video_room_id: @old_event, meeting_url: @old_link} =
             Repo.reload!(ctx.meeting)
  end

  describe "an event moved to another calendar" do
    setup do
      event = %{"id" => @moved_event, "iCalUId" => @uid, "isOrganizer" => true}

      stub(OutlookCalendarAPIMock, :find_events_by_ical_uid, fn _integration, @uid ->
        {:ok, [Map.put(event, "calendarId", "own-projects")]}
      end)

      stub(OutlookCalendarAPIMock, :get_event, fn
        _integration, @old_event -> {:error, :not_found, "ErrorItemNotFound"}
        _integration, @moved_event -> {:ok, event}
      end)

      %{event: event}
    end

    test "is updated where it is, and its Teams meeting kept", ctx do
      expect_moved_event_updated()

      assert :ok = CalendarEventSync.update(ctx.meeting.id, 1)

      assert_received {:updated, %{provider_event_id: @moved_event}, data}
      assert data.start_time == ctx.meeting.start_time

      assert %{
               provider_event_id: @moved_event,
               calendar_path: "own-projects",
               video_room_id: @moved_event,
               meeting_url: @old_link
             } = Repo.reload!(ctx.meeting)

      refute_enqueued(worker: VideoRoomWorker)
      refute_enqueued(worker: EmailWorker)
    end

    test "gets no second copy when the booking has no room on it", ctx do
      without_room(ctx.meeting)
      expect_moved_event_updated()

      assert :ok = CalendarEventSync.update(ctx.meeting.id, 1)

      assert %{provider_event_id: @moved_event, calendar_path: "own-projects"} =
               Repo.reload!(ctx.meeting)
    end

    test "is found by the UID the last sync cached when the booking has none", ctx do
      ctx.meeting |> Changeset.change(provider_event_ical_uid: nil) |> Repo.update!()

      insert(:provider_calendar_event,
        calendar_integration: ctx.calendar,
        provider: "outlook",
        uid: @uid,
        provider_event_id: @old_event
      )

      expect_moved_event_updated()

      assert :ok = CalendarEventSync.update(ctx.meeting.id, 1)
      assert %{provider_event_id: @moved_event} = Repo.reload!(ctx.meeting)
    end

    test "is not taken for the host's when only a guest's copy is found", ctx do
      copy = %{ctx.event | "isOrganizer" => false}

      stub(OutlookCalendarAPIMock, :get_event, fn
        _integration, @old_event -> {:error, :not_found, "ErrorItemNotFound"}
        _integration, @moved_event -> {:ok, copy}
      end)

      assert :skipped = CalendarEventSync.update(ctx.meeting.id, 1)
      assert_kept(ctx.meeting)
      assert_link_check_asked()
    end
  end

  describe "an event that cannot be said to be gone" do
    test "is looked for again when the search is not answered", ctx do
      stub(OutlookCalendarAPIMock, :find_events_by_ical_uid, fn _integration, @uid ->
        {:error, :server_error, "ServiceUnavailable"}
      end)

      assert {:error, :server_error} = CalendarEventSync.update(ctx.meeting.id, 1)
      assert_kept(ctx.meeting)
      refute_enqueued(worker: EmailWorker)
    end

    # The connection itself was not refused, so its owner is not asked to
    # reconnect it.
    test "is looked for again when another person's calendar refuses the search", ctx do
      stub(OutlookCalendarAPIMock, :find_events_by_ical_uid, fn _integration, @uid ->
        {:error, :unauthorized, "ErrorAccessDenied"}
      end)

      assert {:error, :event_search_refused} = CalendarEventSync.update(ctx.meeting.id, 1)
      assert_kept(ctx.meeting)
      assert Repo.reload!(ctx.calendar).needs_reauth == ctx.calendar.needs_reauth
    end

    test "keeps its link, and the host is asked to check it, without a UID", ctx do
      ctx.meeting |> Changeset.change(provider_event_ical_uid: nil) |> Repo.update!()
      assert Repo.all(ProviderCalendarEventSchema) == []

      assert :skipped = CalendarEventSync.update(ctx.meeting.id, 1)
      assert_kept(ctx.meeting)
      assert_link_check_asked()
    end

    test "has the host asked about the event where the booking has no room on it", ctx do
      without_room(ctx.meeting)
      ctx.meeting |> Changeset.change(provider_event_ical_uid: nil) |> Repo.update!()

      assert :skipped = CalendarEventSync.update(ctx.meeting.id, 1)

      assert %{provider_event_id: @old_event} = Repo.reload!(ctx.meeting)

      assert_enqueued(
        worker: EmailWorker,
        args: %{"action" => "send_external_booking_change", "meeting_id" => ctx.meeting.id}
      )
    end
  end

  test "a new event is kept with the UID it is later found by", ctx do
    expect(Tymeslot.CalendarMock, :create_event, fn _data, _meeting ->
      {:ok, CreatedEvent.provider_minted(@new_event, ical_uid: "uid-of-the-new")}
    end)

    assert :ok = CalendarEventSync.update(ctx.meeting.id, 1)

    assert %{provider_event_id: @new_event, provider_event_ical_uid: "uid-of-the-new"} =
             Repo.reload!(ctx.meeting)
  end

  test "a link that went with the event Tymeslot deleted is replaced without a UID", ctx do
    ctx.meeting
    |> Changeset.change(provider_event_ical_uid: nil, deleted_calendar_event_id: @old_event)
    |> Repo.update!()

    expect_new_event()
    assert :ok = CalendarEventSync.update(ctx.meeting.id, 1)

    assert %{
             provider_event_id: @new_event,
             video_room_id: nil,
             meeting_url: nil,
             deleted_calendar_event_id: nil
           } = Repo.reload!(ctx.meeting)

    assert [_job] = all_enqueued(worker: VideoRoomWorker)
  end

  test "an event that answers after all is no longer taken for deleted", ctx do
    ctx.meeting |> Changeset.change(deleted_calendar_event_id: @old_event) |> Repo.update!()
    stub(Tymeslot.CalendarMock, :update_event, fn @old_event, _data, _meeting -> :ok end)

    assert :ok = CalendarEventSync.update(ctx.meeting.id, 1)
    assert %{deleted_calendar_event_id: nil} = Repo.reload!(ctx.meeting)
  end

  defp expect_moved_event_updated do
    test_pid = self()

    stub(Tymeslot.CalendarMock, :update_event, fn
      @old_event, _data, _meeting ->
        {:error, :not_found}

      @moved_event, data, meeting ->
        send(test_pid, {:updated, meeting, data})
        :ok
    end)
  end

  defp without_room(meeting) do
    meeting
    |> Changeset.change(video_room_id: nil, video_integration_id: nil, meeting_url: nil)
    |> Repo.update!()
  end

  # No event is created either: the mock has no `create_event` to answer with.
  defp assert_kept(meeting) do
    assert %{provider_event_id: @old_event, video_room_id: @old_event, meeting_url: @old_link} =
             Repo.reload!(meeting)

    refute_enqueued(worker: VideoRoomWorker)
  end

  defp assert_link_check_asked,
    do: assert_enqueued(worker: EmailWorker, args: %{"action" => "send_video_room_out_of_reach"})

  # Reports the old link when the new event still carries it anywhere.
  defp expect_new_event do
    test_pid = self()

    expect(Tymeslot.CalendarMock, :create_event, fn data, _meeting ->
      if inspect(data, limit: :infinity, printable_limit: :infinity) =~ @old_link,
        do: send(test_pid, {:written, @old_link})

      {:ok, CreatedEvent.from_provider_event(%{"uid" => @new_event})}
    end)
  end
end
