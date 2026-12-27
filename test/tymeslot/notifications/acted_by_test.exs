defmodule Tymeslot.Notifications.ActedByTest do
  @moduledoc """
  Each way of cancelling or moving a meeting tells the host's chat channels
  who did it (`Tymeslot.Notifications.Actor`): the attendee, the host, or the
  host's calendar.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :notifications
  @moduletag :bookings
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.WorkerTestHelpers
  import Tymeslot.Test.ChannelFanoutJobs, only: [run_channel_fanout: 0]

  alias Ecto.Changeset
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.Bookings.FollowCalendar
  alias Tymeslot.Bookings.HostMove
  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.Meetings
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.SlackWorker
  alias Tymeslot.Workers.TelegramWorker
  alias Tymeslot.Workers.VideoRoomWorker

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()
    TestMocks.stub_no_calendar_events()

    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      slack_notifications_allowed: true,
      telegram_notifications_allowed: true
    )

    user = insert(:user)
    profile = insert(:profile, user: user, timezone: "UTC")
    _schedule = open_schedule_for(profile)

    events = ["meeting.cancelled", "meeting.rescheduled"]
    insert(:slack_integration, user: user, events: events)
    insert(:telegram_integration, user: user, events: events)

    %{user: user, meeting: insert(:meeting, organizer_user: user)}
  end

  # Clear of the setup's meeting: a host has one meeting at a time.
  defp later(days) do
    start_time = DateTime.add(DateTime.utc_now(:second), days, :day)
    %{start_time: start_time, end_time: DateTime.add(start_time, 60, :minute)}
  end

  describe "a cancellation" do
    test "through the booking's own link is the attendee's", %{meeting: meeting} do
      assert {:ok, _cancelled} = Meetings.cancel_meeting(meeting)
      assert_told("meeting.cancelled", "attendee")
    end

    test "through that link by the signed-in host is the host's", %{meeting: meeting} do
      assert {:ok, _cancelled} = Meetings.cancel_meeting(meeting, acted_by: :host)
      assert_told("meeting.cancelled", "host")
    end

    test "from the dashboard is the host's", %{user: user, meeting: meeting} do
      assert {:ok, _cancelled} = Meetings.cancel_meeting_with_refund(meeting, user.id, :none)
      assert_told("meeting.cancelled", "host")
    end

    test "by deleting the event is the calendar's", %{meeting: meeting} do
      assert {:ok, _cancelled} = Cancel.execute_external(meeting)
      assert_told("meeting.cancelled", "calendar")
    end

    test "of a held request is told the same way", %{user: user} do
      held =
        insert(
          :meeting,
          Map.merge(later(6), %{
            organizer_user: user,
            status: :awaiting_approval,
            approval_deadline_at: DateTime.add(DateTime.utc_now(:second), 12, :hour)
          })
        )

      assert {:ok, _withdrawn} = Meetings.cancel_meeting(held)
      assert_told("meeting.cancelled", "attendee")
    end
  end

  describe "a move" do
    test "by the attendee is the attendee's", %{user: user, meeting: meeting} do
      assert {:ok, _moved} = Reschedule.execute(meeting.uid, new_params(), user.id)
      assert_told("meeting.rescheduled", "attendee")
    end

    test "through the booking's link by the signed-in host is the host's",
         %{user: user, meeting: meeting} do
      assert {:ok, _moved} =
               Reschedule.execute(meeting.uid, new_params(), user.id, acted_by: :host)

      assert_told("meeting.rescheduled", "host")
    end

    test "in the host's calendar is the calendar's", %{meeting: meeting} do
      {new_start, new_end} = a_day_later(meeting)

      assert {:ok, _moved} = FollowCalendar.execute(meeting, new_start, new_end)
      assert_told("meeting.rescheduled", "calendar")
    end

    test "from the dashboard is the host's", %{user: user, meeting: meeting} do
      managed = meeting |> Changeset.change(managed_by_host: true) |> Repo.update!()
      {new_start, _new_end} = a_day_later(managed)

      assert {:ok, _moved} = HostMove.move(managed.uid, new_start, user.id)
      assert_told("meeting.rescheduled", "host")
    end

    test "is still the calendar's when the video room's job announces it", %{user: user} do
      integration = insert(:video_integration, user: user, provider: "mirotalk")

      meeting =
        insert(
          :meeting,
          Map.merge(later(6), %{
            organizer_user: user,
            video_integration_id: integration.id,
            video_room_id: nil
          })
        )

      {new_start, new_end} = a_day_later(meeting)

      assert {:ok, _moved} = FollowCalendar.execute(meeting, new_start, new_end)
      run_channel_fanout()
      assert all_enqueued(worker: TelegramWorker) == []

      [job] = all_enqueued(worker: VideoRoomWorker, args: %{"meeting_id" => meeting.id})
      expect_mirotalk_success()
      assert :ok = perform_job(VideoRoomWorker, job.args)

      assert_told("meeting.rescheduled", "calendar")
    end
  end

  # A second move, by someone else, is told too, not taken for a duplicate of
  # the first still waiting to be sent.
  test "a move by the host is not absorbed by the attendee's", %{user: user, meeting: meeting} do
    assert {:ok, moved} = Reschedule.execute(meeting.uid, new_params(), user.id)
    {new_start, new_end} = a_day_later(moved)
    assert {:ok, _moved} = FollowCalendar.execute(moved, new_start, new_end)

    run_channel_fanout()
    actors = Enum.map(all_enqueued(worker: TelegramWorker), & &1.args["acted_by"])
    assert Enum.sort(actors) == ["attendee", "calendar"]
  end

  defp assert_told(event_type, actor) do
    run_channel_fanout()

    for worker <- [TelegramWorker, SlackWorker] do
      assert [%{args: %{"event_type" => ^event_type, "acted_by" => ^actor}}] =
               all_enqueued(worker: worker)
    end
  end

  defp new_params do
    %{
      date: Date.to_string(Date.add(Date.utc_today(), 4)),
      time: "15:00",
      duration: "30min",
      user_timezone: "UTC"
    }
  end

  defp a_day_later(meeting),
    do: {DateTime.add(meeting.start_time, 1, :day), DateTime.add(meeting.end_time, 1, :day)}
end
