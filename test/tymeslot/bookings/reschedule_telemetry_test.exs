defmodule Tymeslot.Bookings.RescheduleTelemetryTest do
  use Tymeslot.DataCase, async: true

  @moduletag :bookings

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.MeetingTestHelpers

  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.TestMocks

  @event [:tymeslot, :booking, :rescheduled]

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()
    TestMocks.stub_no_calendar_events()

    %{user: user} = create_always_bookable_profile()

    new_params = %{
      date: Date.to_string(Date.add(Date.utc_today(), 2)),
      time: "2:00 PM",
      duration: "60min",
      user_timezone: "America/New_York"
    }

    %{meeting: insert_meeting_for_user(user), new_params: new_params}
  end

  test "counts a booker's reschedule as the booker's", %{meeting: meeting, new_params: new_params} do
    ref = TelemetryCapture.attach([@event])

    assert {:ok, _updated} =
             Reschedule.execute(meeting.uid, new_params, meeting.organizer_user_id)

    assert_received {@event, ^ref, %{count: 1}, %{by: :booker}}
  end

  test "does not count a refused reschedule", %{meeting: meeting, new_params: new_params} do
    ref = TelemetryCapture.attach([@event])
    {:ok, _meeting} = MeetingQueries.update_meeting(meeting, %{status: :cancelled})

    assert {:error, {:not_reschedulable, :cancelled}} =
             Reschedule.execute(meeting.uid, new_params, meeting.organizer_user_id)

    refute_received {@event, ^ref, _measurements, _metadata}
  end
end
