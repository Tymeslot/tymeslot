defmodule TymeslotWeb.Dashboard.PollBookedTimesTest do
  @moduledoc """
  A poll's results while the host's bookings change under them: a candidate time
  is marked as soon as another booking has it, and can be confirmed again as soon
  as that booking gives it up. The calendar is asked again only for a time given
  up or in conflict with it, and the other times keep their answers meanwhile.
  """
  use TymeslotWeb.LiveCase, async: true

  @moduletag :polls
  @moduletag :live

  import Mox, only: [stub: 3]
  import Tymeslot.AuthTestHelpers
  import Tymeslot.Factory
  import TymeslotWeb.PollDashboardHelpers

  alias Ecto.Changeset
  alias Tymeslot.Availability
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

  setup %{conn: conn} do
    TestMocks.setup_calendar_mocks(events: [])

    user = insert(:user, onboarding_completed_at: DateTime.utc_now())
    insert(:profile, user: user, timezone: "Europe/Tallinn")
    insert(:calendar_integration, user: user, is_active: true)
    poll = insert(:poll, user: user, status: :open, meeting_type_id: nil)

    [slot1, slot2] =
      for day <- [2, 3] do
        start_time = DateTime.add(DateTime.utc_now(:second), day, :day)

        insert(:poll_time_slot,
          poll: poll,
          start_time: start_time,
          end_time: DateTime.add(start_time, 1, :hour),
          position: day
        )
      end

    # A time is confirmed for whoever voted.
    guest = insert(:poll_participant, poll: poll, voted_at: DateTime.utc_now(:second))
    insert(:poll_vote, participant: guest, time_slot: slot1, response: :yes)

    conn = conn |> init_test_session(%{}) |> fetch_session() |> log_in_user(user)
    {:ok, conn: conn, user: user, poll: poll, slot1: slot1, slot2: slot2}
  end

  for status <- [:confirmed, :awaiting_payment] do
    test "a slot can be confirmed once a booking that is #{status} gives it up", %{
      conn: conn,
      user: user,
      poll: poll,
      slot1: slot1,
      slot2: slot2
    } do
      meeting = book(user, slot1, unquote(status))
      busy_during(slot2)

      {:ok, view, _html} = live(conn, ~p"/dashboard/polls")
      select_poll(view, poll)
      assert has_element?(view, "#poll-slot-#{slot1.id}-booked")

      # The other time keeps its answer while the calendar is asked again.
      test_pid = self()

      stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _from, _to ->
        send(test_pid, {:asked, self()})
        receive do: (:answer -> {:ok, []})
      end)

      release(view, meeting)
      assert_receive {:asked, check}
      refute has_element?(view, "#poll-slot-#{slot1.id}-booked")
      assert has_element?(view, "#poll-slot-#{slot2.id}", "Calendar conflict")

      send(check, :answer)
      await_slot_health(view)
      refute has_element?(view, "#poll-slot-#{slot2.id}", "Calendar conflict")

      assert confirm_slot(view, slot1) =~ "This poll is confirmed"
    end
  end

  test "the refusal of a time goes with the booking it was refused for", %{
    conn: conn,
    user: user,
    poll: poll,
    slot1: slot1
  } do
    {:ok, view, _html} = live(conn, ~p"/dashboard/polls")
    select_poll(view, poll)
    meeting = book(user, slot1, :confirmed)
    assert confirm_slot(view, slot1) =~ "This time is no longer free"
    await_slot_health(view)

    release(view, meeting)
    refute render(view) =~ "This time is no longer free"
    await_slot_health(view)
  end

  test "the refusal of a time goes with a booking given up while the check runs", %{
    conn: conn,
    user: user,
    poll: poll,
    slot1: slot1
  } do
    {:ok, view, _html} = live(conn, ~p"/dashboard/polls")
    select_poll(view, poll)
    meeting = book(user, slot1, :confirmed)
    test_pid = self()

    stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _from, _to ->
      send(test_pid, {:asked, self()})
      receive do: (:answer -> {:ok, []})
    end)

    assert confirm_slot(view, slot1) =~ "This time is no longer free"
    assert_receive {:asked, _first_check}

    release(view, meeting)
    assert_receive {:asked, second_check}
    send(second_check, :answer)
    await_slot_health(view)

    refute render(view) =~ "This time is no longer free"
  end

  test "a booking made while the results are open is shown without asking the calendar", %{
    conn: conn,
    user: user,
    poll: poll,
    slot1: slot1
  } do
    {:ok, view, _html} = live(conn, ~p"/dashboard/polls")
    select_poll(view, poll)

    stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _from, _to ->
      flunk("the calendar was asked")
    end)

    book(user, slot1, :confirmed)
    availability_changed(view, user.id)

    assert has_element?(view, "#poll-slot-#{slot1.id}-booked")
    refute has_element?(view, "[data-testid='poll-slot-health-checking']")
  end

  # Its event is deleted by a job, after the booking has given up the time.
  test "the event of a booking given up clears its conflict once it is deleted", %{
    conn: conn,
    user: user,
    poll: poll,
    slot1: slot1
  } do
    meeting = book(user, slot1, :confirmed)
    busy_during(slot1)

    {:ok, view, _html} = live(conn, ~p"/dashboard/polls")
    select_poll(view, poll)

    release(view, meeting)
    await_slot_health(view)
    assert has_element?(view, "#poll-slot-#{slot1.id}", "Calendar conflict")

    TestMocks.setup_calendar_mocks(events: [])
    availability_changed(view, user.id)
    await_slot_health(view)
    refute has_element?(view, "#poll-slot-#{slot1.id}", "Calendar conflict")
  end

  # The check reads the bookings first, then waits for the calendar.
  test "a booking given up while the check runs does not hold its slot", %{
    conn: conn,
    user: user,
    poll: poll,
    slot1: slot1
  } do
    meeting = book(user, slot1, :confirmed)
    test_pid = self()

    stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _from, _to ->
      send(test_pid, {:asked, self()})
      receive do: (:answer -> {:ok, []})
    end)

    {:ok, view, _html} = live(conn, ~p"/dashboard/polls")

    view
    |> element("button[phx-click='select_poll'][phx-value-id='#{poll.id}']")
    |> render_click()

    assert_receive {:asked, first_check}
    release(view, meeting)
    send(first_check, :answer)

    # That check read the booking, so another takes its place.
    assert_receive {:asked, second_check}
    send(second_check, :answer)
    await_slot_health(view)

    refute has_element?(view, "#poll-slot-#{slot1.id}-booked")
  end

  defp select_poll(view, poll) do
    view
    |> element("button[phx-click='select_poll'][phx-value-id='#{poll.id}']")
    |> render_click()

    await_slot_health(view)
  end

  defp confirm_slot(view, slot) do
    view
    |> element("#poll-slot-#{slot.id} button[phx-click='request_confirm_slot']")
    |> render_click()

    view |> element("#confirm-slot-modal [data-testid='confirm-slot']") |> render_click()
  end

  defp book(user, slot, status) do
    insert(:meeting,
      organizer_user_id: user.id,
      status: status,
      start_time: slot.start_time,
      end_time: slot.end_time
    )
  end

  # Cancelled, as a booking whose payment or verification lapses is too.
  defp release(view, meeting) do
    meeting |> Changeset.change(status: :cancelled) |> Repo.update!()
    availability_changed(view, meeting.organizer_user_id)
  end

  # The page passes the news on to the polls component in a message of its own,
  # which it has queued once it answers this render.
  defp availability_changed(view, user_id) do
    Availability.changed(user_id)
    render(view)
  end

  defp busy_during(slot) do
    TestMocks.setup_calendar_mocks(
      events: [%{summary: "Dentist", start_time: slot.start_time, end_time: slot.end_time}]
    )
  end
end
