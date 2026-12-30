defmodule TymeslotWeb.Live.Scheduling.ArrowWhileLoadingTest do
  @moduledoc """
  A visitor who moves the calendar on before its first availability has
  arrived stays where they went: the answer fills in the days, and the page
  picks none for them.

  The fetch runs in a task, as in production, against a host's calendar that
  answers when the test says so. On the frozen day, Tuesday 22 December 2026,
  the six-week grid of January leads with free days of December, and the week
  after is still in December, so a page that went on to land the visitor on
  their first free day would move either arrow's calendar back.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :scheduling
  @moduletag :availability
  @moduletag :live

  import Mox
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.BookingTestHelpers
  alias Tymeslot.Test.ClockHelpers
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.BookingDriver.Page
  alias TymeslotWeb.ThemeTestMatrix

  @later "[data-intent='later']:not([data-alternate]):not([disabled])"
  @earlier "[data-intent='earlier']:not([data-alternate]):not([disabled])"

  setup tags do
    Mox.set_mox_from_context(tags)
    TestMocks.setup_all_mocks()
    ClockHelpers.freeze_clock(~U[2026-12-22 10:00:00Z])
    with_scoped_config(:tymeslot, :async_availability_fetch, true)
    :ok
  end

  for theme <- ThemeTestMatrix.all() do
    @tag :capture_log
    test "#{theme.name}: moving on while the calendar loads is kept", %{conn: conn} do
      view = open_on_loading_calendar(conn, unquote(theme.id), "movedon")
      opened = position(view)

      view |> element(@later) |> render_click()
      moved_to = position(view)
      assert moved_to != opened

      answer_calendar(view)

      assert position(view) == moved_to
      assert Page.assigns(view).selected_date in [nil, ""]
    end

    @tag :capture_log
    test "#{theme.name}: a visitor back where they started still lands on the first free day",
         %{conn: conn} do
      view = open_on_loading_calendar(conn, unquote(theme.id), "wentback")
      opened = position(view)

      view |> element(@later) |> render_click()
      view |> element(@earlier) |> render_click()
      assert position(view) == opened

      answer_calendar(view)

      assert Page.assigns(view).selected_date == "2026-12-22"
    end
  end

  defp position(view) do
    assigns = Page.assigns(view)

    %{
      month: Date.new!(assigns.current_year, assigns.current_month, 1),
      week: assigns.current_week_start
    }
  end

  defp open_on_loading_calendar(conn, theme_id, username) do
    %{profile: profile} =
      BookingTestHelpers.seed_booking_account(theme_id, "#{username}#{theme_id}", "Etc/UTC")

    test = self()

    stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end ->
      send(test, {:reading, self()})

      receive do
        :answer -> {:ok, []}
      end
    end)

    {:ok, view, _html} = live(conn, "/#{profile.username}?timezone=Etc/UTC")

    # A page that defaults an only type offers no choice of it.
    type = List.first(BookingDriver.meeting_types(view)) || Page.assigns(view).selected_duration
    BookingDriver.choose_meeting_type(view, type)
    BookingDriver.continue(view)

    assert Page.assigns(view).availability_status == :loading
    view
  end

  # Answers every read of the host's calendar until the page has its days.
  defp answer_calendar(view) do
    wait_until(fn ->
      answer_waiting_reads()
      Page.assigns(view).availability_status == :loaded
    end)

    Page.sync(view)
  end

  defp answer_waiting_reads do
    receive do
      {:reading, reader} ->
        send(reader, :answer)
        answer_waiting_reads()
    after
      0 -> :ok
    end
  end
end
