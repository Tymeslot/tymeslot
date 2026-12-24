defmodule Tymeslot.Meetings.MissingEventRoomTest do
  @moduledoc """
  A host deletes the Outlook event of a booking whose Teams meeting was that
  event. When the booking next moves, calendar sync writes it a new event, and
  the booking gets a meeting on that one in place of the link that is dead.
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
  alias Tymeslot.Meetings.CalendarEventSync
  alias Tymeslot.Repo
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.VideoRoomWorker

  setup :verify_on_exit!

  @account_id "entra-oid-organiser"
  @old_event "AAMk-deleted-event"
  @new_event "AAMk-new-event"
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

    %{meeting: meeting}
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
