defmodule Tymeslot.Bookings.WherebyBookingLifecycleTest do
  @moduledoc """
  A booking on a Whereby integration from end to end: the booking and the room
  job it queues, a reschedule, a cancellation, the daily clean-up, and what a
  throttled request or a revoked API key does to them. The queued jobs are
  drained from the queue. Only the HTTP client is stubbed, playing Whereby.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :video
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.Bookings.Orchestrator
  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Video.VideoIntegrationSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.ExpiredVideoRoomCleanupWorker
  alias Tymeslot.Workers.VideoRoomWorker
  alias Tymeslot.Workers.VideoSyncWorker

  @meetings_url "https://api.whereby.dev/v1/meetings"
  @room_id "9cf691bf"
  @room_url "https://example.whereby.com/4f1c2d"
  @host_url @room_url <> "?roomKey=host"
  @timezone "Europe/Berlin"

  setup :verify_on_exit!

  setup do
    TestMocks.setup_calendar_mocks()
    TestMocks.setup_email_mocks()
    with_scoped_config(:tymeslot, :video_room_retention_days, 7)

    %{user: user} = create_always_bookable_profile()
    integration = insert(:whereby_video_integration, user: user)

    meeting_type =
      insert(:meeting_type,
        user: user,
        duration_minutes: 30,
        allow_video: true,
        video_integration_id: integration.id
      )

    %{user: user, integration: integration, meeting_type: meeting_type}
  end

  test "a booking keeps its room through a reschedule months ahead, and cancelling deletes it",
       ctx do
    booked = book_with_room(ctx)

    assert %{
             video_room_id: @room_id,
             video_provider: "whereby",
             attendee_video_url: @room_url,
             organizer_video_url: @host_url
           } = booked

    new_start = DateTime.add(booked.start_time, 60, :day)

    # No expectation is set, so any request to Whereby fails the test.
    assert {:ok, _rescheduled} =
             Reschedule.execute(booked.uid, slot_params(new_start), ctx.user.id)

    assert %{failure: 0, discard: 0} = drain_video_rooms()

    rescheduled = Repo.reload!(booked)
    assert DateTime.compare(rescheduled.start_time, new_start) == :eq
    assert %{video_room_id: @room_id, attendee_video_url: @room_url} = rescheduled

    # The room Whereby was asked for is still there at the new time.
    assert_received {:room_created, %{"endDate" => end_date}}
    assert {:ok, end_date, 0} = DateTime.from_iso8601(end_date)
    assert DateTime.after?(end_date, rescheduled.end_time)

    assert {:ok, _cancelled} = Cancel.execute(Repo.get_by!(MeetingSchema, uid: booked.uid))
    expect_delete(204)
    assert %{success: 1, failure: 0} = drain_video_rooms()

    assert %{status: :cancelled, video_room_id: nil, attendee_video_url: nil} =
             Repo.reload!(booked)
  end

  test "the daily clean-up deletes the room a week after the meeting", ctx do
    held = ctx |> book_with_room() |> move_into_past(8)

    assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})
    expect_delete(204)
    assert %{success: 1, failure: 0} = drain_video_rooms()

    assert Repo.reload!(held).video_room_id == nil
  end

  test "a throttled room creation waits and then gives the booking its room", ctx do
    booked = book(ctx)

    expect(HTTPClientMock, :post, fn @meetings_url, _body, _headers, _opts -> answer(429) end)
    assert %{snoozed: 1, failure: 0} = drain_video_rooms()
    assert Repo.reload!(booked).video_room_id == nil

    expect_create()
    assert %{success: 1, failure: 0} = drain_video_rooms(with_scheduled: true)
    assert Repo.reload!(booked).video_room_id == @room_id
  end

  test "a revoked API key flags the integration and is not tried again", ctx do
    booked = book(ctx)

    expect(HTTPClientMock, :post, 1, fn @meetings_url, _body, _headers, _opts -> answer(401) end)
    assert %{discard: 1, failure: 0} = drain_video_rooms()

    assert Repo.reload!(booked).video_room_id == nil
    refute_enqueued(worker: VideoRoomWorker)

    assert %{needs_reauth: true, sync_error: "Whereby refused the API key." <> _rest} =
             Repo.get!(VideoIntegrationSchema, ctx.integration.id)
  end

  test "a revoked API key met while deleting a room flags the integration and keeps the room",
       ctx do
    booked = book_with_room(ctx)
    assert {:ok, _cancelled} = Cancel.execute(Repo.get_by!(MeetingSchema, uid: booked.uid))

    expect_delete(401)
    assert %{discard: 1, failure: 0} = drain_video_rooms()

    refute_enqueued(worker: VideoSyncWorker)
    assert Repo.reload!(booked).video_room_id == @room_id
    assert Repo.get!(VideoIntegrationSchema, ctx.integration.id).needs_reauth
  end

  # ----- Whereby -----

  defp expect_create do
    test = self()

    expect(HTTPClientMock, :post, fn @meetings_url, body, headers, _opts ->
      assert {"Authorization", "Bearer whereby-key-123456"} in headers
      send(test, {:room_created, Jason.decode!(body)})

      answer(201, %{
        "meetingId" => @room_id,
        "roomUrl" => @room_url,
        "hostRoomUrl" => @host_url
      })
    end)
  end

  defp expect_delete(status) do
    expect(HTTPClientMock, :delete, fn @meetings_url <> "/" <> @room_id, _headers, _opts ->
      answer(status)
    end)
  end

  defp answer(status, body \\ ""), do: {:ok, %Req.Response{status: status, body: body}}

  # ----- bookings -----

  defp drain_video_rooms(opts \\ []),
    do: Oban.drain_queue(Keyword.merge([queue: :video_rooms], opts))

  defp book_with_room(ctx) do
    booked = book(ctx)
    expect_create()
    assert %{success: 1, failure: 0} = drain_video_rooms()
    Repo.reload!(booked)
  end

  defp book(%{user: user, meeting_type: meeting_type}) do
    # A whole hour three days from now, so the open schedule always offers it.
    start_time = %{
      DateTime.add(DateTime.utc_now(:second), 3, :day)
      | hour: 13,
        minute: 0,
        second: 0
    }

    params = %{
      form_data: %{"name" => "Ada Lovelace", "email" => "ada@example.com", "message" => ""},
      meeting_params:
        start_time
        |> slot_params()
        |> Map.merge(%{
          organizer_user_id: user.id,
          meeting_type_id: meeting_type.id,
          with_video_room: true
        })
    }

    assert {:ok, %MeetingSchema{} = booked} =
             Orchestrator.submit_booking(params, organizer_user_id: user.id)

    booked
  end

  defp slot_params(start_time) do
    local = DateTime.shift_zone!(start_time, @timezone)

    %{
      date: Date.to_iso8601(DateTime.to_date(local)),
      time: Calendar.strftime(local, "%H:%M"),
      duration: "30min",
      user_timezone: @timezone
    }
  end

  # Time passing: the meeting keeps its length and ends `days` ago.
  defp move_into_past(meeting, days) do
    end_time = DateTime.add(DateTime.utc_now(:second), -days, :day)

    meeting
    |> Changeset.change(start_time: DateTime.add(end_time, -30, :minute), end_time: end_time)
    |> Repo.update!()
  end
end
