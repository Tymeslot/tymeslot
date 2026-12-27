defmodule TymeslotWeb.Live.Scheduling.FixedDatesSeriesTest do
  @moduledoc """
  A series of a fixed-date group type: the picker for its later sessions
  offers the dates the host planned, not the times of their availability
  schedule, and books a seat on each.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :integration
  @moduletag :scheduling
  @moduletag :live

  import Mox
  import Tymeslot.BookingTestHelpers, only: [seed_booking_account: 3]
  import Tymeslot.Factory
  import Tymeslot.Test.ClockHelpers, only: [freeze_clock: 1]

  alias Ecto.Changeset
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver

  @attendee %{name: "Ada Guest", email: "ada@example.com"}

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    TestMocks.setup_all_mocks()
    # A Monday, so the week's planned dates share the picker's first week.
    freeze_clock(~U[2027-03-29 12:00:00Z])
  end

  @tag :capture_log
  test "the later sessions are picked from the planned dates", %{conn: conn} do
    {view, [first, second]} = open_form_for_both(conn)
    BookingDriver.submit(view, @attendee)

    assert PlannedSessions.participant_count(first) == 1
    assert PlannedSessions.participant_count(second) == 1
  end

  @tag :capture_log
  test "a later date given another length while the form is open books none", %{conn: conn} do
    {view, [first, second]} = open_form_for_both(conn)

    second
    |> Changeset.change(end_time: DateTime.add(second.end_time, 30, :minute))
    |> Repo.update!()

    BookingDriver.submit(view, @attendee)

    wait_until(fn -> render(view) =~ "The host has changed how long this meeting lasts." end)
    assert PlannedSessions.participant_count(first) == 0
    assert PlannedSessions.participant_count(second) == 0
  end

  # A connected page hears of the change and lists the new end, so its submission
  # would state that one: the visitor is told before they can make it.
  @tag :capture_log
  test "a later date the host gives another length has the visitor choose again", %{conn: conn} do
    {view, [_first, second]} = open_form_for_both(conn)

    {:ok, _longer} =
      PlannedSessions.move(second, second.organizer_user_id, second.start_time, nil,
        duration_minutes: 90
      )

    assert_sent_back_to_the_dates(view)
  end

  @tag :capture_log
  test "so does one whose end changed in the host's own calendar", %{conn: conn} do
    {view, [_first, second]} = open_form_for_both(conn)

    second
    |> Changeset.change(end_time: DateTime.add(second.end_time, 30, :minute))
    |> Repo.update!()

    send(view.pid, :refresh_availability)
    assert_sent_back_to_the_dates(view)
  end

  @tag :capture_log
  test "a refresh that finds the dates as they were leaves the form open", %{conn: conn} do
    {view, [first, second]} = open_form_for_both(conn)

    send(view.pid, :refresh_availability)
    BookingDriver.submit(view, @attendee)

    assert PlannedSessions.participant_count(first) == 1
    assert PlannedSessions.participant_count(second) == 1
  end

  defp assert_sent_back_to_the_dates(view) do
    wait_until(fn -> render(view) =~ "The host has changed how long this meeting lasts." end)
    refute has_element?(view, "form[data-fact='attendee']")
  end

  # The details form of a series of two planned dates, the later one picked
  # in the series picker.
  defp open_form_for_both(conn) do
    username = "fixed-series-#{System.unique_integer([:positive])}"
    # A host with an open schedule, whose times the type does not offer.
    %{user: user} = seed_booking_account("1", username, "Etc/UTC")
    venue = insert(:venue, user: user, name: "Main Hall")

    meeting_type =
      insert(:meeting_type,
        user: user,
        name: "Evening Course",
        duration_minutes: 60,
        max_participants: 10,
        fixed_dates: true,
        series_mode: :flexible,
        series_min_occurrences: 2,
        series_max_occurrences: 2,
        locations: [in_person_location([venue])]
      )

    [first, second] =
      for starts_at <- [~U[2027-04-01 20:00:00Z], ~U[2027-04-02 20:00:00Z]] do
        {:ok, session} = PlannedSessions.add(meeting_type, user.id, starts_at)
        session
      end

    {:ok, view, _html} = live(conn, "/#{username}/evening-course?timezone=Etc/UTC")

    BookingDriver.pick_slot(view, "2027-04-01", "8:00 PM")
    BookingDriver.continue(view)

    view |> element("[data-testid='series-add']") |> render_click()
    render_async(view)

    assert values(view, "series-picker-day", "data-date") == ["2027-04-02"]

    unless has_element?(view, "[data-testid='series-picker-time']"),
      do: view |> element("[data-testid='series-picker-day']") |> render_click()

    view |> element("[data-testid='series-picker-time']") |> render_click()
    render_async(view)

    BookingDriver.continue(view)

    {view, [first, second]}
  end

  defp values(view, testid, attribute) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.find("[data-testid='#{testid}']")
    |> Enum.flat_map(&Floki.attribute(&1, attribute))
  end
end
