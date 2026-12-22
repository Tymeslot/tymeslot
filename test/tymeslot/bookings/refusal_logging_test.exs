defmodule Tymeslot.Bookings.RefusalLoggingTest do
  # Lowers the global Logger level to read info lines.
  use Tymeslot.DataCase, async: false

  @moduletag :bookings
  @moduletag sync: :logger

  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.Bookings.Policy
  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.Test.LogCapture

  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.MeetingTestHelpers

  setup do
    %{user: user} = create_always_bookable_profile()
    meeting = insert_meeting_for_user(user, %{start_offset: -2 * 86_400})

    LogCapture.attach(logger_level: :info, scope: :test)

    %{user: user, meeting: meeting}
  end

  test "asking whether a meeting can be changed logs nothing", %{meeting: meeting} do
    assert {:error, {:not_cancellable, :past}} = Policy.can_cancel_meeting?(meeting)
    assert {:error, {:not_reschedulable, :past}} = Policy.can_reschedule_meeting?(meeting)

    assert LogCapture.drain() == []
  end

  test "a refused cancellation is logged once, without the meeting's uid", %{meeting: meeting} do
    assert {:error, {:not_cancellable, :past}} = Cancel.execute(meeting)

    assert [event] = LogCapture.drain()
    assert LogCapture.message_text(event.msg) == "Meeting cancellation blocked by policy"
    assert event.meta.meeting_id == meeting.id
    refute LogCapture.dump(event) =~ meeting.uid
  end

  test "a refused reschedule is logged once, without the meeting's uid", %{
    user: user,
    meeting: meeting
  } do
    assert {:error, {:not_reschedulable, :past}} =
             Reschedule.execute(meeting.uid, %{}, user.id)

    assert_one_reschedule_refusal(meeting, "{:not_reschedulable, :past}")
  end

  test "a booker moving a meeting its host manages is logged as refused", %{user: user} do
    meeting = insert_meeting_for_user(user, %{managed_by_host: true})

    assert {:error, :managed_by_host} = Reschedule.execute(meeting.uid, %{}, user.id)

    assert_one_reschedule_refusal(meeting, ":managed_by_host")
  end

  defp assert_one_reschedule_refusal(meeting, reason) do
    assert [event] = LogCapture.drain()
    assert LogCapture.message_text(event.msg) == "Meeting reschedule blocked by policy"
    assert %{meeting_id: id, reason: ^reason} = event.meta
    assert id == meeting.id
    refute LogCapture.dump(event) =~ meeting.uid
  end
end
