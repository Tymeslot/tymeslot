defmodule Tymeslot.Bookings.RescheduleDeletedMeetingTypeTest do
  @moduledoc """
  Moving a request still awaiting approval after its host deleted the
  meeting type it was made on.

  Deleting the type leaves the meeting with no type, which on its own reads
  as an ad-hoc booking and so as ungated. The booker moves a confirmed
  booking on a gated type, so it is held again; the host deletes the type;
  the booker moves the request once more from the reschedule link in their
  confirmation. Confirming it there would let them approve their own request.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.MeetingTestHelpers

  @moduletag :bookings
  @moduletag :meetings

  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.Bookings.RescheduleGate
  alias Tymeslot.Meetings.Approval
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.Workers.ApprovalExpiryWorker
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()
    TestMocks.stub_no_calendar_events()
    :ok
  end

  # The type's own window (12 hours) differs from the default one (24), so
  # the window a moved request gets shows which type it was gated on.
  defp move_held_request(delete_type?) do
    %{user: user} = create_always_bookable_profile()

    meeting_type =
      insert(:meeting_type,
        user: user,
        user_id: user.id,
        requires_approval: true,
        approval_window_hours: 12
      )

    meeting =
      insert_meeting_for_user(user, %{meeting_type_id: meeting_type.id, status: :confirmed})

    {:ok, held} = Reschedule.execute(meeting.uid, move_to(2), user.id)
    assert held.status == :awaiting_approval

    if delete_type?, do: {:ok, _deleted} = MeetingTypes.delete_meeting_type(meeting_type)

    {:ok, moved} = Reschedule.execute(meeting.uid, move_to(3), user.id)
    moved
  end

  defp move_to(days_ahead) do
    %{
      date: Date.to_string(Date.add(Date.utc_today(), days_ahead)),
      time: "2:00 PM",
      duration: "60min",
      user_timezone: "America/New_York"
    }
  end

  defp reload(meeting), do: Repo.get!(MeetingSchema, meeting.id)

  defp window_hours(meeting),
    do: DateTime.diff(meeting.approval_deadline_at, meeting.approval_requested_at) / 3600

  test "returns the request to the gate on the default window instead of confirming it" do
    moved = move_held_request(true)

    assert is_nil(moved.meeting_type_id)
    assert moved.status == :awaiting_approval
    assert is_nil(moved.approval_resolved_at)
    assert reload(moved).status == :awaiting_approval
    assert window_hours(moved) == 24

    # The first move already queued an expiry job; only one at the new
    # deadline shows the request was gated again rather than left on it.
    assert [%{scheduled_at: scheduled_at}] =
             all_enqueued(worker: ApprovalExpiryWorker, args: %{"meeting_id" => moved.id})

    assert_in_delta DateTime.diff(scheduled_at, moved.approval_deadline_at), 0, 1
  end

  test "with the type kept, holds the request on the type's own window" do
    moved = move_held_request(false)

    assert moved.meeting_type_id
    assert moved.status == :awaiting_approval
    assert window_hours(moved) == 12
  end

  test "leaves the host able to approve the moved request" do
    moved = move_held_request(true)

    assert {:ok, confirmed} = Approval.approve(reload(moved))
    assert confirmed.status == :confirmed
  end

  test "holds the request when the meeting still carries the deleted type's id" do
    # A type deleted after the meeting was read but before its type was
    # looked up resolves no type for a meeting whose `meeting_type_id` is set.
    start_time = DateTime.add(DateTime.utc_now(:second), 3, :day)

    assert %{status: :awaiting_approval, approval_deadline_at: %DateTime{}} =
             RescheduleGate.attributes(
               nil,
               start_time,
               %{status: :awaiting_approval, meeting_type_id: 123}
             )
  end
end
