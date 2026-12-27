defmodule Tymeslot.Bookings.CancelledWhileProviderWaitsTest do
  @moduledoc """
  A booking cancelled, or changed, while its video room or its calendar event
  is still on its way: nobody hears of it as a new booking after its
  cancellation, and neither the room nor the event outlives it.

  The room is Whereby's, with only its HTTP API played, and the calendar is the
  provider mock; the booking, its cancellation and the jobs are real.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :video
  @moduletag :calendar
  @moduletag :notifications
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Test.ChannelFanoutJobs, only: [run_channel_fanout: 0]

  alias Ecto.Changeset
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.Bookings.Orchestrator
  alias Tymeslot.CalendarMock
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.SlackWorker
  alias Tymeslot.Workers.TelegramWorker
  alias Tymeslot.Workers.VideoRoomWorker
  alias Tymeslot.Workers.VideoSyncWorker
  alias Tymeslot.Workers.WebhookWorker

  @meetings_url "https://api.whereby.dev/v1/meetings"
  @room_id "9cf691bf"
  @timezone "Europe/Berlin"

  setup :verify_on_exit!

  setup do
    TestMocks.setup_calendar_mocks()
    TestMocks.setup_email_mocks()

    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      slack_notifications_allowed: true,
      telegram_notifications_allowed: true
    )

    %{user: user} = create_always_bookable_profile()
    integration = insert(:whereby_video_integration, user: user)

    meeting_type =
      insert(:meeting_type,
        user: user,
        duration_minutes: 30,
        allow_video: true,
        video_integration_id: integration.id
      )

    events = ["meeting.created", "meeting.cancelled", "meeting.rescheduled"]
    insert(:slack_integration, user: user, events: events, is_active: true)
    insert(:telegram_integration, user: user, events: events, is_active: true)
    insert(:webhook, user: user, events: events, is_active: true)

    %{user: user, booked: book(user, meeting_type)}
  end

  describe "a booking cancelled while its room job waits" do
    test "gets no room and is not announced", %{booked: booked} do
      expect(HTTPClientMock, :post, fn @meetings_url, _body, _headers, _opts -> answer(429) end)
      assert %{snoozed: 1} = drain_video_rooms()

      cancel(booked)

      # No request to Whereby is expected any more, so one fails the test.
      assert %{discard: 1, success: 0} = drain_video_rooms(with_scheduled: true)

      assert Repo.reload!(booked).video_room_id == nil
      assert_only_its_cancellation_is_told()
    end

    test "gets none either once recovery has announced it without a link", %{booked: booked} do
      down()
      assert {:snooze, _seconds} = run_room_job(booked, attempt: 5)
      assert told("meeting.created") == [:slack, :telegram, :webhook]

      cancel(booked)

      assert {:discard, reason} = run_room_job(booked, attempt: 6)
      assert VideoRoomWorker.expected_outcome?(reason)
      assert told("meeting.created") == [:slack, :telegram, :webhook]
    end
  end

  describe "a booking cancelled while the provider is being asked for its room" do
    test "is not announced, and the room is deleted", %{booked: booked} do
      expect(HTTPClientMock, :post, fn @meetings_url, _body, _headers, _opts ->
        cancel(booked)
        room()
      end)

      assert {:discard, reason} = run_room_job(booked)
      assert VideoRoomWorker.expected_outcome?(reason)

      assert Repo.reload!(booked).video_room_id == nil
      assert_only_its_cancellation_is_told()

      assert [%{args: release}] = all_enqueued(worker: VideoSyncWorker)
      assert %{"action" => "release", "room_id" => @room_id} = release

      expect(HTTPClientMock, :delete, fn @meetings_url <> "/" <> @room_id, _headers, _opts ->
        answer(204)
      end)

      assert :ok = perform_job(VideoSyncWorker, release)
    end

    test "is not announced as recovery gives up on the room for now", %{booked: booked} do
      stub(HTTPClientMock, :post, fn @meetings_url, _body, _headers, _opts ->
        cancel(booked)
        {:error, %Mint.TransportError{reason: :econnrefused}}
      end)

      assert {:discard, reason} = run_room_job(booked, attempt: 5)
      assert VideoRoomWorker.expected_outcome?(reason)
      assert_only_its_cancellation_is_told()
    end

    test "is not announced as the provider turns out to be unusable", %{booked: booked} do
      stub(HTTPClientMock, :post, fn @meetings_url, _body, _headers, _opts ->
        cancel(booked)
        answer(401)
      end)

      assert {:discard, _reason} = run_room_job(booked)
      assert_only_its_cancellation_is_told()
    end
  end

  describe "a booking that changed otherwise while its room job waited" do
    test "is left to the approval when a move sent it back to the host", %{booked: booked} do
      amend(booked, status: :awaiting_approval)
      expect_room()

      assert :ok = run_room_job(booked)

      # The approval announces the booking, which it can do once only.
      assert %{video_room_id: @room_id, announced_at: nil} = Repo.reload!(booked)
      assert told("meeting.created") == []
    end

    test "still gets its room, and integrations hear of it, while a new time is awaited",
         %{booked: booked} do
      amend(booked, reschedule_requested_at: DateTime.utc_now(:second))
      expect_room()

      assert :ok = run_room_job(booked)

      assert Repo.reload!(booked).video_room_id == @room_id
      assert told("meeting.created") == [:slack, :telegram, :webhook]
    end

    test "is not announced as moved to a time that no longer holds", %{booked: booked} do
      args = %{
        "meeting_id" => booked.id,
        "announce" => "rescheduled",
        "previous_start_time" => DateTime.to_iso8601(DateTime.add(booked.start_time, -1, :day)),
        "previous_end_time" => DateTime.to_iso8601(DateTime.add(booked.end_time, -1, :day)),
        "start_time" => DateTime.to_iso8601(booked.start_time)
      }

      amend(booked, reschedule_requested_at: DateTime.utc_now(:second))
      expect_room()

      assert :ok = perform_job(VideoRoomWorker, args)
      assert told("meeting.rescheduled") == []
      assert emails("send_reschedule_emails") == []
    end
  end

  describe "a booking cancelled before its calendar event is written" do
    test "is not written to the calendar", %{booked: booked} do
      expect(CalendarMock, :create_event, 0, fn _data, _ctx -> {:error, :unexpected} end)
      cancel(booked)

      assert :ok = run_calendar_job("create", booked)
    end

    test "has the event deleted that was created meanwhile", %{user: user, booked: booked} do
      integration = insert(:calendar_integration, user: user)

      stub(CalendarMock, :get_booking_integration_info, fn _ctx ->
        {:ok, %{integration_id: integration.id, calendar_path: "primary"}}
      end)

      test_pid = self()

      stub(CalendarMock, :delete_event, fn "late-event", _ctx, _opts ->
        send(test_pid, :event_deleted)
        :ok
      end)

      # The deletion the cancellation asks for runs before the provider has
      # answered, so it knows of no event to delete.
      expect(CalendarMock, :create_event, fn _data, _ctx ->
        cancel(booked)
        assert %{failure: 0} = Oban.drain_queue(queue: :calendar_events)
        refute_enqueued(worker: CalendarEventWorker)
        {:ok, %CreatedEvent{provider_event_id: "late-event"}}
      end)

      assert :ok = run_calendar_job("create", booked)
      refute_received :event_deleted

      assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :calendar_events)
      assert_received :event_deleted
    end

    # It is still asking the provider for an event it does not know.
    test "has it deleted even while its first deletion is running", %{user: user, booked: booked} do
      integration = insert(:calendar_integration, user: user)

      stub(CalendarMock, :get_booking_integration_info, fn _ctx ->
        {:ok, %{integration_id: integration.id, calendar_path: "primary"}}
      end)

      expect(CalendarMock, :create_event, fn _data, _ctx ->
        cancel(booked)
        assert [deletion] = calendar_deletions()
        deletion |> Changeset.change(state: "executing") |> Repo.update!()
        {:ok, %CreatedEvent{provider_event_id: "late-event"}}
      end)

      assert :ok = run_calendar_job("create", booked)
      assert [deletion] = calendar_deletions()

      expect(CalendarMock, :delete_event, fn "late-event", _ctx, _opts -> :ok end)
      assert :ok = perform_job(CalendarEventWorker, deletion.args)
    end
  end

  # ----- What people and integrations were told -----

  defp assert_only_its_cancellation_is_told do
    assert told("meeting.created") == []
    assert told("meeting.cancelled") == [:slack, :telegram, :webhook]
    assert emails("send_confirmation_emails") == []
    assert [_cancellation] = emails("send_cancellation_emails")
  end

  defp told(event) do
    run_channel_fanout()

    for {channel, worker} <- [
          slack: SlackWorker,
          telegram: TelegramWorker,
          webhook: WebhookWorker
        ],
        _job <- all_enqueued(worker: worker, args: %{"event_type" => event}),
        do: channel
  end

  defp emails(action), do: all_enqueued(worker: EmailWorker, args: %{"action" => action})

  # ----- Whereby -----

  defp expect_room,
    do: expect(HTTPClientMock, :post, fn @meetings_url, _body, _headers, _opts -> room() end)

  defp down do
    stub(HTTPClientMock, :post, fn @meetings_url, _body, _headers, _opts ->
      {:error, %Mint.TransportError{reason: :econnrefused}}
    end)
  end

  defp room do
    answer(201, %{
      "meetingId" => @room_id,
      "roomUrl" => "https://example.whereby.com/4f1c2d",
      "hostRoomUrl" => "https://example.whereby.com/4f1c2d?roomKey=host"
    })
  end

  defp answer(status, body \\ ""), do: {:ok, %Req.Response{status: status, body: body}}

  # ----- The booking and its jobs -----

  defp drain_video_rooms(opts \\ []),
    do: Oban.drain_queue(Keyword.merge([queue: :video_rooms], opts))

  defp run_room_job(booked, opts \\ []),
    do: perform_job(VideoRoomWorker, %{"meeting_id" => booked.id, "announce" => true}, opts)

  defp run_calendar_job(action, booked),
    do: perform_job(CalendarEventWorker, %{"action" => action, "meeting_id" => booked.id})

  # Those not running yet.
  defp calendar_deletions,
    do: all_enqueued(worker: CalendarEventWorker, args: %{"action" => "delete"})

  defp cancel(booked),
    do: assert({:ok, _cancelled} = Cancel.execute(Repo.get!(MeetingSchema, booked.id)))

  defp amend(booked, changes),
    do: MeetingSchema |> Repo.get!(booked.id) |> Changeset.change(changes) |> Repo.update!()

  defp book(user, meeting_type) do
    # A whole hour three days from now, so the open schedule always offers it.
    start_time = %{
      DateTime.add(DateTime.utc_now(:second), 3, :day)
      | hour: 13,
        minute: 0,
        second: 0
    }

    local = DateTime.shift_zone!(start_time, @timezone)

    params = %{
      form_data: %{"name" => "Ada Lovelace", "email" => "ada@example.com", "message" => ""},
      meeting_params: %{
        date: Date.to_iso8601(DateTime.to_date(local)),
        time: Calendar.strftime(local, "%H:%M"),
        duration: "30min",
        user_timezone: @timezone,
        organizer_user_id: user.id,
        meeting_type_id: meeting_type.id,
        with_video_room: true
      }
    }

    assert {:ok, %MeetingSchema{} = booked} =
             Orchestrator.submit_booking(params, organizer_user_id: user.id)

    booked
  end
end
