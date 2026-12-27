defmodule Tymeslot.Notifications.Email.OvertakenWhileWaitingTest do
  @moduledoc """
  A booking's emails can wait a day and a half for their organiser's own email
  account. Which of them still go out when the booking has been called off, sent
  back for approval, or is over by the time they run.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :emails
  @moduletag :notifications

  import Mox
  import Tymeslot.Factory

  alias Tymeslot.EmailServiceMock
  alias Tymeslot.Meetings.GuestQueries
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Notifications.EmailHandlers

  setup :verify_on_exit!

  # Every email the bookings below can send, reported to the test.
  setup do
    test_pid = self()

    for {fun, recipient} <- [
          send_appointment_confirmation_to_organizer: :organizer,
          send_appointment_confirmation_to_attendee: :attendee,
          send_cancellation_email_to_organizer: :organizer,
          send_cancellation_email_to_attendee: :attendee,
          send_reschedule_email_to_organizer: :organizer,
          send_reschedule_email_to_attendee: :attendee,
          send_guest_reschedule: :guest,
          send_guest_confirmation: :guest,
          send_guest_cancellation: :guest
        ] do
      stub(EmailServiceMock, fun, fn _email, _details ->
        send(test_pid, {:sent, recipient})
        {:ok, "sent"}
      end)
    end

    stub(EmailServiceMock, :send_seat_update_to_organizer, fn _event, _email, _details ->
      send(test_pid, {:sent, :organizer})
      {:ok, "sent"}
    end)

    :ok
  end

  describe "a confirmation" do
    test "is dropped for a booking cancelled meanwhile" do
      assert_dropped("send_confirmation_emails", booking(ahead(), status: :cancelled))
    end

    test "is dropped once the host asked the attendee for a new time, as that and not a cancellation" do
      meeting = booking(ahead(), reschedule_requested_at: DateTime.utc_now(:second))

      assert "Reschedule requested" = assert_dropped("send_confirmation_emails", meeting)
    end

    test "is dropped for a booking a move sent back to the host for approval" do
      assert_dropped("send_confirmation_emails", booking(ahead(), status: :awaiting_approval))
    end

    test "is dropped once the meeting is over" do
      assert_dropped("send_confirmation_emails", booking(over()))
    end

    test "is dropped for the guests still to be invited too" do
      meeting = booking(over(), organizer_email_sent: true, attendee_email_sent: true)

      assert_dropped("send_confirmation_emails", meeting)
    end

    test "is sent while the meeting is under way" do
      assert :ok = run("send_confirmation_emails", booking(under_way()))
      assert sent() == [:attendee, :guest, :organizer]
    end
  end

  describe "a cancellation" do
    test "is sent for a meeting still ahead" do
      assert :ok = run("send_cancellation_emails", booking(ahead(), status: :cancelled))
      assert sent() == [:attendee, :guest, :organizer]
    end

    test "is dropped for a meeting that is over" do
      assert_dropped("send_cancellation_emails", booking(over(), status: :cancelled))
    end

    # The attendee was still to pick a new time, so the original one passing
    # did not end the meeting for them.
    test "is sent past the original time while the attendee could still pick a new one" do
      requested_at = DateTime.add(DateTime.utc_now(:second), -1, :day)
      meeting = booking(over(), status: :cancelled, reschedule_requested_at: requested_at)

      assert :ok = run("send_cancellation_emails", meeting)
      assert sent() == [:attendee, :guest, :organizer]
    end

    test "is dropped past the original time once that request had lapsed" do
      requested_at =
        DateTime.add(DateTime.utc_now(:second), -MeetingState.reschedule_answer_days(), :day)

      meeting = booking(over(), status: :cancelled, reschedule_requested_at: requested_at)

      assert_dropped("send_cancellation_emails", meeting)
    end
  end

  describe "the notice of a move" do
    test "is sent while the meeting is under way to people never told of the booking" do
      assert :ok = run_move(booking(under_way()))
      assert sent() == [:attendee, :guest, :organizer]
    end

    test "is sent then when the attendee alone was never told" do
      assert :ok = run_move(booking(under_way(), organizer_email_sent: true))
      assert :attendee in sent()
    end

    test "is sent then when a guest alone was never told" do
      told = [organizer_email_sent: true, attendee_email_sent: true]

      assert :ok = run_move(booking(under_way(), told))
      assert :guest in sent()
    end

    test "is dropped once the meeting has started when all were told of the booking" do
      told = [organizer_email_sent: true, attendee_email_sent: true]
      assert_discarded(under_way() |> booking(told) |> guests_told() |> run_move())
    end

    # The booker of a poll's meeting is one of its guests.
    test "is dropped then for a meeting whose host alone is confirmed to" do
      told = [organizer_email_sent: true, managed_by_host: true]
      assert_discarded(under_way() |> booking(told) |> guests_told() |> run_move())
    end

    # The series' own email confirmed it, and stamps nothing on the session.
    test "is dropped then for a session of a series" do
      series = insert(:booking_series)
      assert_discarded(run_move(booking(under_way(), series_id: series.id)))
    end

    test "is dropped once the meeting is over" do
      assert_discarded(run_move(booking(over())))
    end
  end

  describe "a group seat" do
    test "is confirmed while the meeting is ahead, and not once it is over" do
      assert :ok = run_seat("send_seat_confirmation_emails", seat(ahead()))
      assert sent() == [:attendee, :organizer]

      assert_seat_dropped("send_seat_confirmation_emails", seat(over()))
    end

    test "given up is cancelled while the meeting is ahead, and not once it is over" do
      cancelled = [cancelled_at: DateTime.utc_now(:second)]

      assert :ok = run_seat("send_seat_cancellation_emails", seat(ahead(), [], cancelled))
      assert sent() == [:attendee, :organizer]

      assert_seat_dropped("send_seat_cancellation_emails", seat(over(), [], cancelled))
    end

    test "is told of the host's cancellation while the meeting is ahead, and not once it is over" do
      cancelled = [status: :cancelled]

      assert :ok = run_seat("send_seat_meeting_cancellation", seat(ahead(), cancelled))
      assert sent() == [:attendee]

      assert_seat_dropped("send_seat_meeting_cancellation", seat(over(), cancelled))
    end
  end

  defp ahead, do: starting_in(24 * 60)
  defp under_way, do: starting_in(-10)
  defp over, do: starting_in(-120)

  defp starting_in(minutes) do
    start_time = DateTime.add(DateTime.utc_now(:second), minutes, :minute)
    [start_time: start_time, end_time: DateTime.add(start_time, 30, :minute)]
  end

  defp booking(times, attrs \\ []) do
    meeting =
      insert(
        :meeting,
        [first_announced_at: DateTime.utc_now(:second)]
        |> Keyword.merge(times)
        |> Keyword.merge(attrs)
      )

    {:ok, [_guest]} = Guests.create_for_meeting(meeting.id, ["guest@example.com"])
    meeting
  end

  defp guests_told(meeting) do
    for guest <- GuestQueries.list_unsent_for_meeting(meeting.id),
        do: GuestQueries.mark_confirmation_sent(guest, DateTime.utc_now(:second))

    meeting
  end

  defp seat(times, meeting_attrs \\ [], seat_attrs \\ []) do
    meeting = insert(:group_meeting, Keyword.merge(times, meeting_attrs))
    insert(:participant, Keyword.put(seat_attrs, :meeting, meeting))
  end

  defp run(action, meeting),
    do: EmailHandlers.execute_email_action(action, %{"meeting_id" => meeting.id})

  defp run_move(meeting) do
    EmailHandlers.execute_email_action("send_reschedule_emails", %{
      "meeting_id" => meeting.id,
      "rescheduled_to" => DateTime.to_iso8601(meeting.start_time),
      "status" => "confirmed",
      "original" => %{
        "start_time" => DateTime.to_iso8601(DateTime.add(meeting.start_time, 1, :day)),
        "end_time" => DateTime.to_iso8601(DateTime.add(meeting.end_time, 1, :day))
      }
    })
  end

  defp run_seat(action, seat) do
    EmailHandlers.execute_email_action(action, %{
      "meeting_id" => seat.meeting_id,
      "participant_id" => seat.id,
      "slot_freed" => false
    })
  end

  defp assert_dropped(action, meeting), do: assert_discarded(run(action, meeting))
  defp assert_seat_dropped(action, seat), do: assert_discarded(run_seat(action, seat))

  defp assert_discarded(outcome) do
    assert {:discard, reason} = outcome
    assert EmailHandlers.expected_discard?(reason)
    assert sent() == []
    reason
  end

  defp sent(found \\ []) do
    receive do
      {:sent, recipient} -> sent([recipient | found])
    after
      0 -> Enum.sort(found)
    end
  end
end
