defmodule Tymeslot.Bookings.MovedBeforeConfirmationTest do
  @moduledoc """
  A booking moved while its confirmation still waits, for its video room or
  for the host's own email account. Everyone is told once, by the notice of
  the move, whichever job wakes first.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :emails
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Test.ClockHelpers
  import Tymeslot.MeetingTestHelpers
  import Tymeslot.Test.ChannelFanoutJobs, only: [run_channel_fanout: 0]

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Bookings.FollowCalendar
  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.EmailServiceMock
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Meetings.Approval
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Notifications.Events
  alias Tymeslot.Notifications.Orchestrator
  alias Tymeslot.Notifications.Recipients
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks
  alias Tymeslot.Utils.DateTimeUtils
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.SlackWorker
  alias Tymeslot.Workers.TelegramWorker
  alias Tymeslot.Workers.VideoRoomWorker
  alias Tymeslot.Workers.WebhookWorker
  alias Tymeslot.ZoomOAuthHelperMock

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()
    TestMocks.stub_no_calendar_events()
    test_pid = self()

    for {fun, email} <- [
          send_appointment_confirmation_to_organizer: {:confirmation, :organizer},
          send_appointment_confirmation_to_attendee: {:confirmation, :attendee},
          send_guest_confirmation: {:confirmation, :guest},
          send_reschedule_email_to_organizer: {:move, :organizer},
          send_reschedule_email_to_attendee: {:move, :attendee},
          send_guest_reschedule: {:move, :guest}
        ] do
      stub(EmailServiceMock, fun, fn _email, _details ->
        send(test_pid, {:sent, email})
        {:ok, :sent}
      end)
    end

    :ok
  end

  test "a move tells everyone once" do
    meeting = unconfirmed_booking(requires_approval: false)

    assert {:ok, %{status: :confirmed}} = move(meeting)

    run_in_order(["send_confirmation_emails", "send_reschedule_emails"])
    assert sent() == [move: :attendee, move: :guest, move: :organizer]
  end

  test "a move the host has to approve tells everyone once, and still reminds them" do
    meeting = unconfirmed_booking(requires_approval: true)

    assert {:ok, %{status: :awaiting_approval}} = move(meeting)
    assert {:ok, _confirmed} = Approval.approve(Repo.get!(MeetingSchema, meeting.id))

    run_in_order(["send_confirmation_emails", "send_reschedule_emails"])
    assert sent() == [move: :attendee, move: :guest, move: :organizer]

    assert_enqueued(
      worker: EmailWorker,
      args: %{"action" => "send_reminder_emails", "meeting_id" => meeting.id}
    )
  end

  # Nobody has heard of the booking at all, so it is still worth saying while
  # it goes on, as its confirmation would have been.
  for {minutes_in, told} <- [{10, [move: :attendee, move: :guest, move: :organizer]}, {61, []}] do
    test "a move whose notice gets out #{minutes_in} minutes into the meeting tells #{length(told)}" do
      meeting = unconfirmed_booking(requires_approval: false)
      assert {:ok, moved} = move(meeting)

      freeze_clock(DateTime.add(moved.start_time, unquote(minutes_in), :minute))
      run_in_order(["send_confirmation_emails", "send_reschedule_emails"])

      assert sent() == unquote(told)
    end
  end

  # The room's job announces the approved booking, after the notice was queued.
  test "a video room made after the host approved the move queues no confirmation" do
    meeting =
      insert_meeting_for_user(insert(:user), %{
        status: :confirmed,
        announced_at: nil,
        first_announced_at: DateTime.utc_now(:second)
      })

    assert {:ok, _scheduled} = Orchestrator.send_reapproval_notifications(meeting)
    assert {:ok, _announced} = Events.meeting_created(meeting)

    args = %{"meeting_id" => meeting.id}
    assert_enqueued(worker: EmailWorker, args: Map.put(args, "action", "send_reschedule_emails"))
    assert_enqueued(worker: EmailWorker, args: Map.put(args, "action", "send_reminder_emails"))

    refute_enqueued(
      worker: EmailWorker,
      args: Map.put(args, "action", "send_confirmation_emails")
    )
  end

  # The job making the room holds the booking's announcement, and the move
  # queues a job of its own to announce the move with the link.
  describe "a booking moved while its video room is being made" do
    for {mover, by} <- [{"its booker", :booker}, {"the host's calendar", :host}],
        {order, sort} <- [{"first", :asc}, {"last", :desc}] do
      test "by #{mover} is told of once, the booking's own job running #{order}" do
        meeting = booking_awaiting_room()

        assert {:ok, moved} = move(meeting, unquote(by))
        run_room_jobs(unquote(sort))
        run_in_order(["send_confirmation_emails", "send_reschedule_emails"])

        assert sent() == [move: :attendee, move: :guest, move: :organizer]
        assert webhooks() == ["meeting.created", "meeting.rescheduled"]

        assert [reminder] =
                 all_enqueued(worker: EmailWorker, args: %{"action" => "send_reminder_emails"})

        assert DateTime.diff(moved.start_time, reminder.scheduled_at, :minute) in 1..1440
      end
    end

    for {mover, by} <- [{"its booker", :booker}, {"the host's calendar", :host}] do
      test "by #{mover} is one chat message, naming the new time" do
        meeting = booking_awaiting_room()
        everything = ["meeting.created", "meeting.rescheduled"]
        subscribe_chats(meeting, slack: everything, telegram: everything)

        assert {:ok, moved} = move(meeting, unquote(by))

        assert [slack: slack, telegram: telegram] = chat_messages()
        assert slack =~ "Booking rescheduled"
        assert telegram =~ "Meeting Rescheduled"
        assert Enum.reject([slack, telegram], &names_start?(&1, moved)) == []
      end

      test "by #{mover} is still a booking to a chat that hears of no moves" do
        meeting = booking_awaiting_room()
        subscribe_chats(meeting, slack: ["meeting.created"], telegram: ["meeting.created"])

        assert {:ok, moved} = move(meeting, unquote(by))

        assert [slack: slack, telegram: telegram] = chat_messages()
        assert slack =~ "New booking"
        assert telegram =~ "New Meeting"
        assert Enum.reject([slack, telegram], &names_start?(&1, moved)) == []
      end
    end

    test "is not announced a second time by a later move" do
      meeting = booking_awaiting_room()

      assert {:ok, moved} = move(meeting, :host)
      assert {:ok, _moved_again} = move(moved, :booker)
      run_room_jobs(:asc)
      run_in_order(["send_confirmation_emails", "send_reschedule_emails"])

      assert sent() == [move: :attendee, move: :guest, move: :organizer]
      assert webhooks() == ["meeting.created", "meeting.rescheduled"]
    end
  end

  defp booking_awaiting_room do
    stub(ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

    stub(HTTPClientMock, :request, fn method, _url, _body, _headers, _opts ->
      room = %{"id" => 222, "join_url" => "https://zoom.us/j/222"}
      status = if method == :post, do: 201, else: 200
      {:ok, %Req.Response{status: status, body: Jason.encode!(room)}}
    end)

    %{user: user} = create_always_bookable_profile()
    zoom = insert(:zoom_video_integration, user: user)
    insert(:webhook, user: user, events: ["meeting.created", "meeting.rescheduled"])

    meeting =
      insert_meeting_for_user(user, %{
        meeting_type_id: insert(:meeting_type, user: user, user_id: user.id).id,
        status: :confirmed,
        announced_at: nil,
        first_announced_at: nil,
        organizer_email_sent: false,
        attendee_email_sent: false,
        video_integration_id: zoom.id,
        video_provider: "zoom",
        video_room_id: nil
      })

    {:ok, _guests} = Guests.create_for_meeting(meeting.id, ["guest@example.com"])
    :ok = VideoRoomWorker.schedule_video_room_creation_with_announcement(meeting.id)
    meeting
  end

  defp subscribe_chats(meeting, slack: slack_events, telegram: telegram_events) do
    with_scoped_config(:tymeslot,
      slack_notifications_allowed: true,
      telegram_notifications_allowed: true
    )

    user = Repo.get!(UserSchema, meeting.organizer_user_id)
    insert(:slack_integration, user: user, events: slack_events)
    insert(:telegram_integration, user: user, events: telegram_events)
  end

  # What each chat is sent, sorted by channel: the messages queued by the move
  # first, then those the room's job queues once the link exists.
  defp chat_messages do
    test_pid = self()

    stub(HTTPClientMock, :post, fn url, body, _headers, _opts ->
      channel = if url =~ "telegram", do: :telegram, else: :slack
      send(test_pid, {:chat, {channel, body}})
      {:ok, %{status: 200, body: ~s({"ok":true})}}
    end)

    run_channel_fanout()
    queued = chat_jobs()
    Enum.each(queued, &run_chat_job/1)
    run_room_jobs(:asc)
    run_channel_fanout()
    Enum.each(chat_jobs() -- queued, &run_chat_job/1)

    Enum.sort(received_chats())
  end

  defp chat_jobs, do: all_enqueued(worker: SlackWorker) ++ all_enqueued(worker: TelegramWorker)

  defp run_chat_job(job), do: Module.safe_concat([job.worker]).perform(%{job | attempt: 1})

  defp received_chats do
    receive do
      {:chat, message} -> [message | received_chats()]
    after
      0 -> []
    end
  end

  defp names_start?(message, meeting) do
    {start_time, _zone} =
      DateTimeUtils.shift_or_utc(meeting.start_time, Recipients.get_organizer_timezone(meeting))

    message =~ Calendar.strftime(start_time, "%d %b %Y") and
      message =~ Calendar.strftime(start_time, "%H:%M")
  end

  defp move(meeting, :booker), do: move(meeting)

  defp move(meeting, :host) do
    start_time = DateTime.add(meeting.start_time, 3, :day)
    FollowCalendar.execute(meeting, start_time, DateTime.add(start_time, 1, :hour))
  end

  defp run_room_jobs(sort) do
    [worker: VideoRoomWorker]
    |> all_enqueued()
    |> Enum.sort_by(& &1.id, sort)
    |> Enum.each(&assert(:ok = perform_job(VideoRoomWorker, &1.args)))
  end

  # The booking events in the order the host's automations were sent them.
  defp webhooks do
    run_channel_fanout()

    [worker: WebhookWorker]
    |> all_enqueued()
    |> Enum.sort_by(& &1.id)
    |> Enum.map(& &1.args["event_type"])
  end

  defp unconfirmed_booking(requires_approval: requires_approval) do
    %{user: user} = create_always_bookable_profile()
    announced_at = DateTime.utc_now(:second)

    meeting_type =
      insert(:meeting_type, user: user, user_id: user.id, requires_approval: requires_approval)

    meeting =
      insert_meeting_for_user(user, %{
        meeting_type_id: meeting_type.id,
        status: :confirmed,
        announced_at: announced_at,
        first_announced_at: announced_at,
        organizer_email_sent: false,
        attendee_email_sent: false
      })

    {:ok, _guests} = Guests.create_for_meeting(meeting.id, ["guest@example.com"])
    :ok = EmailScheduler.schedule_confirmation_emails(meeting.id)
    meeting
  end

  defp move(meeting) do
    params = %{
      date: Date.to_string(Date.add(Date.utc_today(), 2)),
      time: "2:00 PM",
      duration: "60min",
      user_timezone: "America/New_York"
    }

    Reschedule.execute(meeting.uid, params, meeting.organizer_user_id)
  end

  # As the queue would, oldest first: the confirmation has waited longest.
  defp run_in_order(actions) do
    [worker: EmailWorker]
    |> all_enqueued()
    |> Enum.filter(&(&1.args["action"] in actions))
    |> Enum.sort_by(& &1.id)
    |> Enum.each(&perform_job(EmailWorker, &1.args))
  end

  defp sent(sent \\ []) do
    receive do
      {:sent, email} -> sent([email | sent])
    after
      0 -> Enum.sort(sent)
    end
  end
end
