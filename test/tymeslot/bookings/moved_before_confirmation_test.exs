defmodule Tymeslot.Bookings.MovedBeforeConfirmationTest do
  @moduledoc """
  A booking moved while its confirmation still waits for the host's own email
  account. Everyone is told once, by the notice of the move, whichever job
  wakes first.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :emails
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.Test.ClockHelpers
  import Tymeslot.MeetingTestHelpers

  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.EmailServiceMock
  alias Tymeslot.Meetings.Approval
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Notifications.Events
  alias Tymeslot.Notifications.Orchestrator
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.EmailWorker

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
