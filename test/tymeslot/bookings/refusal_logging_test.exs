defmodule Tymeslot.Bookings.RefusalLoggingTest do
  # Lowers the global Logger level to read info lines.
  use TymeslotWeb.ConnCase, async: false

  @moduletag :bookings
  @moduletag sync: :logger

  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.Bookings.HostMove
  alias Tymeslot.Bookings.Policy
  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.Bookings.RescheduleSeat
  alias Tymeslot.Test.LogCapture

  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.Factory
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

    assert_one_refusal(meeting, "Meeting reschedule blocked by policy", ":past")
  end

  test "a host moving a meeting that is over is logged once", %{user: user} do
    meeting =
      insert_meeting_for_user(user, %{start_offset: -3 * 86_400, managed_by_host: true})

    new_start = DateTime.add(DateTime.utc_now(), 2, :day)

    assert {:error, {:not_reschedulable, :past}} =
             HostMove.move(meeting.uid, new_start, user.id)

    assert_one_refusal(meeting, "Meeting reschedule blocked by policy", ":past")
  end

  describe "a seat in a meeting that is over" do
    setup %{meeting: meeting} do
      %{token: insert(:participant, meeting: meeting).management_token}
    end

    test "refuses its move with one line, without the seat's token", %{
      user: user,
      meeting: meeting,
      token: token
    } do
      assert {:error, {:not_reschedulable, :past}} = RescheduleSeat.execute(token, %{}, user.id)

      event = assert_one_refusal(meeting, "Seat move blocked by policy", ":past")
      refute LogCapture.dump(event) =~ token
    end

    test "refuses its cancellation with one line, without the seat's token", %{
      conn: conn,
      meeting: meeting,
      token: token
    } do
      assert conn |> post(~p"/seat/#{token}/cancel") |> html_response(409)

      event = assert_one_refusal(meeting, "Seat cancellation blocked by policy", ":meeting_past")
      refute LogCapture.dump(event) =~ token
    end

    test "logs no refusal for opening its cancel page", %{conn: conn, token: token} do
      assert conn |> get(~p"/seat/#{token}/cancel") |> html_response(409)

      assert refusals() == []
    end
  end

  test "a booker moving a meeting its host manages is logged as refused", %{user: user} do
    meeting = insert_meeting_for_user(user, %{managed_by_host: true})

    assert {:error, :managed_by_host} = Reschedule.execute(meeting.uid, %{}, user.id)

    assert_one_refusal(meeting, "Meeting reschedule blocked by policy", ":managed_by_host")
  end

  # The lines about refusals, leaving out those a web request logs itself.
  defp refusals do
    Enum.filter(LogCapture.drain(), &(LogCapture.message_text(&1.msg) =~ "blocked by policy"))
  end

  defp assert_one_refusal(meeting, message, reason) do
    assert [event] = refusals()
    assert LogCapture.message_text(event.msg) == message
    assert event.meta.meeting_id == meeting.id
    assert event.meta.reason =~ reason
    refute LogCapture.dump(event) =~ meeting.uid
    event
  end
end
