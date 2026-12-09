defmodule TymeslotWeb.Live.Scheduling.RepeatedHourBookingTest do
  @moduledoc """
  A fixed-date group type with sessions in the hour the booker's clocks
  repeat, on every registered theme: the page lists both occurrences apart,
  and the one the booker picks, arrives with in a link, or moves a seat to
  is the one booked.

  Sydney's clocks go back on 4 April 2027: 15:30 UTC is the first 2:30 AM
  there and 16:30 UTC (17:30 in London) the second.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :integration
  @moduletag :scheduling
  @moduletag :live

  import Mox
  import Tymeslot.Factory
  import Tymeslot.Test.ClockHelpers

  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.ThemeTestMatrix

  @day "2027-04-04"
  @first "2:30 AM"
  @second "2:30 AM +10:00"
  @first_start ~U[2027-04-03 15:30:00Z]
  @second_start ~U[2027-04-03 16:30:00Z]
  @attendee %{name: "Ada Guest", email: "ada@example.com", message: ""}

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    TestMocks.setup_all_mocks()
    freeze_clock(~U[2027-03-31 12:00:00Z])

    user = insert(:user)
    insert(:calendar_integration, user: user, is_active: true)
    venue = insert(:venue, user: user, name: "Main Hall")

    meeting_type =
      insert(:meeting_type,
        user: user,
        name: "Open Evening",
        duration_minutes: 30,
        max_participants: 20,
        fixed_dates: true,
        locations: [in_person_location([venue])]
      )

    %{user: user, meeting_type: meeting_type}
  end

  defp insert_page(user, theme) do
    insert(:profile,
      user: user,
      username: "repeated-#{theme}-#{System.unique_integer([:positive])}",
      booking_theme: theme,
      timezone: "Europe/London"
    )
  end

  defp plan(meeting_type, starts_at) do
    {:ok, session} = PlannedSessions.add(meeting_type, meeting_type.user_id, starts_at)
    session
  end

  defp open(profile, params \\ %{}) do
    query = URI.encode_query(Map.put(params, "timezone", "Australia/Sydney"))
    {:ok, view, _html} = live(build_conn(), "/#{profile.username}/open-evening?#{query}")
    view
  end

  defp booked(session), do: PlannedSessions.participant_count(session)

  for %{id: theme, name: name} <- ThemeTestMatrix.registered() do
    describe name do
      @tag :capture_log
      test "books the occurrence the booker picks", %{user: user, meeting_type: meeting_type} do
        first = plan(meeting_type, @first_start)
        second = plan(meeting_type, @second_start)
        profile = insert_page(user, unquote(theme))

        BookingDriver.book(open(profile), date: @day, time: @second, attendee: @attendee)
        assert {booked(first), booked(second)} == {0, 1}

        BookingDriver.book(open(profile),
          date: @day,
          time: @first,
          attendee: %{@attendee | email: "ben@example.com"}
        )

        assert {booked(first), booked(second)} == {1, 1}
      end

      @tag :capture_log
      test "books the occurrence a link names", %{user: user, meeting_type: meeting_type} do
        first = plan(meeting_type, @first_start)
        second = plan(meeting_type, @second_start)
        profile = insert_page(user, unquote(theme))
        query = URI.encode_query(%{date: @day, time: @second, timezone: "Australia/Sydney"})

        {:ok, view, _html} =
          live(build_conn(), "/#{profile.username}/open-evening/book?#{query}")

        # The slot is the link's: nothing is picked on the way to the form.
        wait_until(fn -> has_element?(view, "form[data-fact='attendee']") end)
        BookingDriver.submit(view, @attendee)

        assert {booked(first), booked(second)} == {0, 1}
      end
    end
  end

  for %{id: theme, name: name} <- ThemeTestMatrix.all() do
    @tag :capture_log
    test "#{name} tells the two occurrences apart", %{user: user, meeting_type: meeting_type} do
      plan(meeting_type, @first_start)
      plan(meeting_type, @second_start)
      view = user |> insert_page(unquote(theme)) |> open()

      BookingDriver.pick_slot(view, @day, @second)

      assert has_element?(view, "[data-time='#{@second}'][aria-pressed='true']", "(UTC+10)")
      assert has_element?(view, "[data-time='#{@first}'][aria-pressed='false']", "2:30")
      refute has_element?(view, "[data-time='#{@first}']", "UTC")
      assert has_element?(view, "[data-testid='session-entry']", "(UTC+10)")
    end
  end

  @tag :capture_log
  test "a seat moves to the second occurrence", %{user: user, meeting_type: meeting_type} do
    from = plan(meeting_type, ~U[2027-04-08 08:00:00Z])
    first = plan(meeting_type, @first_start)
    second = plan(meeting_type, @second_start)
    profile = insert_page(user, "1")

    BookingDriver.book(open(profile), date: "2027-04-08", time: "6:00 PM", attendee: @attendee)
    seat = Repo.get_by!(ParticipantSchema, meeting_id: from.id)

    profile
    |> open(%{"reschedule_seat_token" => seat.management_token})
    |> BookingDriver.book(date: @day, time: @second)

    assert {booked(from), booked(first), booked(second)} == {0, 0, 1}
  end
end
