defmodule TymeslotWeb.Live.Scheduling.GroupSeatUpdatesTest do
  @moduledoc """
  Live seat updates on open booking pages: a `{:seat_update, meeting_type_id}`
  message refreshes the displayed date's slots in place. The visitor's
  selection survives unless their slot filled up, in which case they bounce
  back to the schedule step with the slot-taken flash.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :integration
  @moduletag :scheduling
  @moduletag :live

  import Mox
  import Tymeslot.Factory
  import Tymeslot.BookingTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Security.RateLimiter.Limits
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    TestMocks.setup_all_mocks()

    user = insert(:user)

    profile =
      insert(:profile,
        user: user,
        username: "seatwatcher",
        booking_theme: "1",
        timezone: "America/New_York"
      )

    schedule =
      insert(:availability_schedule,
        profile: profile,
        is_default: true,
        advance_booking_days: 30,
        min_advance_hours: 0,
        buffer_before_minutes: 0,
        buffer_after_minutes: 0
      )

    Enum.each(1..7, fn day_of_week ->
      insert(:weekly_availability,
        schedule: schedule,
        day_of_week: day_of_week,
        is_available: true,
        start_time: ~T[09:00:00],
        end_time: ~T[17:00:00]
      )
    end)

    insert(:calendar_integration, user: user, is_active: true)

    meeting_type =
      insert(:meeting_type,
        user: user,
        duration_minutes: 30,
        name: "Watched Group",
        is_active: true,
        allow_guests: true,
        max_participants: 2
      )

    %{profile: profile, user: user, meeting_type: meeting_type}
  end

  @tag :capture_log
  test "seat_update preserves the selection", %{
    conn: conn,
    profile: profile,
    meeting_type: meeting_type
  } do
    view = navigate_to_booking_form(conn, profile, nil)
    %{selected_time: selected_time} = :sys.get_state(view.pid).socket.assigns

    send(view.pid, {:seat_update, meeting_type.id})
    _drain = :sys.get_state(view.pid)

    assigns = :sys.get_state(view.pid).socket.assigns
    assert assigns.selected_time == selected_time
    assert assigns.current_state == :booking
  end

  @tag :capture_log
  test "a burst of seat_update broadcasts coalesces into a single trailing refresh", %{
    conn: conn,
    profile: profile,
    meeting_type: meeting_type
  } do
    view = navigate_to_booking_form(conn, profile, nil)
    # The first broadcast in a quiet period refreshes immediately, so the
    # burst that follows lands inside its debounce window.
    timer = refresh_then_burst(view, meeting_type)
    assert Process.read_timer(timer)

    send(view.pid, {:seat_update, meeting_type.id})
    send(view.pid, {:seat_update, meeting_type.id})

    # Exactly one trailing refresh is scheduled behind the burst, not one per
    # message: three redundant timers would mean three uncached refetches
    # instead of one once the window elapses.
    assert :sys.get_state(view.pid).socket.assigns.seat_update_timer_ref == timer
  end

  @tag :capture_log
  test "a burst after the trailing refresh has run gets a trailing refresh of its own", %{
    conn: conn,
    profile: profile,
    meeting_type: meeting_type
  } do
    view = navigate_to_booking_form(conn, profile, nil)

    first_timer = refresh_then_burst(view, meeting_type)
    assert Process.cancel_timer(first_timer)

    # The debounce window passes, and the timer's own message arrives.
    :sys.replace_state(
      view.pid,
      &update_in(&1.socket.assigns.seat_update_refreshed_at, fn at -> at - :timer.hours(1) end)
    )

    second_timer = refresh_then_burst(view, meeting_type)
    assert Process.read_timer(second_timer)
  end

  @tag :capture_log
  test "a seat booked by someone else leaves the open page one spot fewer", %{
    conn: conn,
    profile: profile,
    meeting_type: meeting_type
  } do
    meeting_type |> Changeset.change(last_spots_threshold: 2) |> Repo.update!()

    watcher = navigate_to_booking_form(conn, profile, nil)
    BookingDriver.back(watcher)
    time = :sys.get_state(watcher.pid).socket.assigns.selected_time
    badge = "[data-fact='time'][data-value='#{time}'] [data-testid='seat-badge']"
    assert has_element?(watcher, badge, "2 spots left")

    # The booking's own broadcast reaches the watcher.
    profile |> open_rivals_form() |> book_as_rival()
    _drain = :sys.get_state(watcher.pid)

    assert has_element?(watcher, badge, "1 spot left")
  end

  @tag :capture_log
  test "a passive refresh that fails to fetch leaves the slot list and the page quiet", %{
    conn: conn,
    profile: profile,
    meeting_type: meeting_type
  } do
    view = navigate_to_booking_form(conn, profile, nil)
    before = :sys.get_state(view.pid).socket.assigns

    stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end ->
      {:error, :all_calendars_unavailable}
    end)

    send(view.pid, {:seat_update, meeting_type.id})
    _drain = :sys.get_state(view.pid)

    assigns = :sys.get_state(view.pid).socket.assigns

    # The booker did nothing wrong: a background refresh failing must not
    # cost them the slot list they already had, nor blame them for it.
    assert assigns.available_slots == before.available_slots
    assert assigns.calendar_error == before.calendar_error
    refute render(view) =~ "No time slots could be loaded"
  end

  @tag :capture_log
  test "seat_update for a different meeting type is a no-op", %{
    conn: conn,
    profile: profile
  } do
    view = navigate_to_booking_form(conn, profile, nil)
    before = :sys.get_state(view.pid).socket.assigns

    send(view.pid, {:seat_update, -1})
    _drain = :sys.get_state(view.pid)

    assigns = :sys.get_state(view.pid).socket.assigns
    assert assigns.selected_time == before.selected_time
    assert assigns.available_slots == before.available_slots
  end

  @tag :capture_log
  test "seat_update that removes the selected slot bounces to the schedule step", %{
    conn: conn,
    profile: profile,
    meeting_type: meeting_type
  } do
    watcher = fill_watchers_slot(conn, profile, meeting_type)

    assigns = :sys.get_state(watcher.pid).socket.assigns
    assert assigns.current_state == :schedule
    assert assigns.selected_time == nil
    assert render(watcher) =~ "This time slot is no longer available"
  end

  # Other bookers cause these refreshes, so they are not charged to the visitor.
  @tag :capture_log
  test "seat_update still refreshes the page of a visitor past the read limit", %{
    conn: conn,
    profile: profile,
    meeting_type: meeting_type
  } do
    watcher = fill_watchers_slot(conn, profile, meeting_type, &exhaust_reads/1)

    assert :sys.get_state(watcher.pid).socket.assigns.current_state == :schedule
    assert render(watcher) =~ "This time slot is no longer available"
  end

  @tag :capture_log
  test "the slot-taken flash is in the theme's voice where it has one", %{
    conn: conn,
    profile: profile,
    meeting_type: meeting_type
  } do
    # The fixture theme ("99") words a taken time as "That time just went."
    profile |> Changeset.change(booking_theme: "99") |> Repo.update!()

    watcher = fill_watchers_slot(conn, profile, meeting_type)

    assert :sys.get_state(watcher.pid).socket.assigns.current_state == :schedule
    assert render(watcher) =~ "That time just went."
    refute render(watcher) =~ "This time slot is no longer available"
  end

  # The watcher selects the first slot and moves on to the booking form, a
  # rival fills the slot (capacity 2, booker plus one guest), and the domain
  # layer's seat update is delivered deterministically. `before_booking` runs
  # on the watcher before the rival books.
  defp fill_watchers_slot(conn, profile, meeting_type, before_booking \\ fn _view -> :ok end) do
    watcher = navigate_to_booking_form(conn, profile, nil)

    rival = open_rivals_form(profile)
    send(rival.pid, {:step_event, :booking, :toggle_guests, nil})
    send(rival.pid, {:step_event, :booking, :add_guest, "companion@example.com"})

    # The booking itself broadcasts a seat update to the watcher too.
    before_booking.(watcher)

    book_as_rival(rival)

    send(watcher.pid, {:seat_update, meeting_type.id})
    _drain = :sys.get_state(watcher.pid)
    watcher
  end

  # The rival is on the booking form, with the same first slot chosen.
  defp open_rivals_form(profile), do: navigate_to_booking_form(build_conn(), profile, nil)

  defp book_as_rival(rival) do
    rival
    |> form("form[phx-submit='submit']", %{
      "booking" => %{"name" => "Rival", "email" => "rival@example.com", "message" => ""}
    })
    |> render_submit()

    wait_until(fn -> render(rival) =~ "rival@example.com" end)
  end

  # One broadcast refreshes at once, the next is left to the trailing timer,
  # which is returned.
  defp refresh_then_burst(view, meeting_type) do
    send(view.pid, {:seat_update, meeting_type.id})
    send(view.pid, {:seat_update, meeting_type.id})
    :sys.get_state(view.pid).socket.assigns.seat_update_timer_ref
  end

  # Past the limit, with nothing left of what the page's last charge covered.
  defp exhaust_reads(view) do
    :sys.replace_state(view.pid, &put_in(&1.socket.assigns[:slot_reads_covered], []))
    ip = :sys.get_state(view.pid).socket.assigns.client_ip

    for _hit <- 1..Limits.fetch!(:booking_slot_read)[:limit],
        do: RateLimiter.check(:booking_slot_read, ip)

    assert {:error, :rate_limited, _message} = RateLimiter.check(:booking_slot_read, ip)
  end
end
