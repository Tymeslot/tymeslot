defmodule TymeslotWeb.Live.Scheduling.SlowCalendarRetryTest do
  @moduledoc """
  A visitor whose host's calendar server is slow is told so with a way to try
  again, on every theme, and books once the read they started has finished:
  trying again lands them on the first free day, as an ordinary arrival does,
  unless they have moved the calendar meanwhile.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :scheduling
  @moduletag :calendar
  @moduletag :live

  import Mox
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.BookingTestHelpers
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.BookingDriver.Page
  alias TymeslotWeb.ThemeTestMatrix

  # Not the copy a page draws for another screen size.
  @retry "[data-testid='retry-availability']:not([data-alternate])"

  setup tags do
    Mox.set_mox_from_context(tags)
    TestMocks.setup_all_mocks()
    :ok
  end

  for theme <- ThemeTestMatrix.registered() do
    @tag :capture_log
    test "#{theme.name}: the visitor tries again and books", %{conn: conn} do
      view = open_on_slow_calendar(conn, unquote(theme.id), "slowcal")
      answer_and_retry(view)

      # The first free day of the month that loaded, chosen by the page.
      assert %{selected_date: landed, month_availability_map: days} = Page.assigns(view)
      assert landed == days |> Enum.filter(&elem(&1, 1)) |> Enum.map(&elem(&1, 0)) |> Enum.min()

      BookingDriver.pick_first_slot(view, [])
      assert %{selected_date: date, selected_time: time} = Page.assigns(view)
      assert is_binary(date) and is_binary(time)
      refute_received {:reading, _another}
    end

    @tag :capture_log
    test "#{theme.name}: trying again leaves a visitor who moved the calendar there", %{
      conn: conn
    } do
      view = open_on_slow_calendar(conn, unquote(theme.id), "slowmove")

      send(view.pid, {:step_event, Page.assigns(view).current_state, :next_month, nil})
      wait_until(fn -> Page.assigns(view).availability_status == :error end)

      moved_to = position(view)
      answer_and_retry(view)

      assert position(view) == moved_to
      assert Page.assigns(view).selected_date == nil
    end
  end

  defp position(view),
    do: Map.take(Page.assigns(view), [:current_year, :current_month, :current_week_start])

  # The calendar, on a page whose first read of the host's calendar is still
  # waiting for the server when the visitor's wait runs out.
  defp open_on_slow_calendar(conn, theme_id, username) do
    %{profile: profile} =
      BookingTestHelpers.seed_booking_account(
        theme_id,
        "#{username}#{theme_id}",
        "America/New_York"
      )

    test = self()

    stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end ->
      send(test, {:reading, self()})

      receive do
        :answer -> {:ok, []}
      end
    end)

    with_scoped_config(:tymeslot, :visitor_calendar_wait_ms, 20)
    {:ok, view, _html} = live(conn, "/#{profile.username}?timezone=#{profile.timezone}")

    # A page that defaults an only type offers no choice of it.
    type =
      List.first(BookingDriver.meeting_types(view)) || Page.assigns(view).selected_duration

    BookingDriver.choose_meeting_type(view, type)
    BookingDriver.continue(view)
    BookingDriver.load(view)

    assert Page.assigns(view).availability_status == :error
    assert has_element?(view, @retry, "Try again")
    view
  end

  # The server answers the read under way, and the visitor presses Try again.
  defp answer_and_retry(view) do
    assert_receive {:reading, reader}
    ref = Process.monitor(reader)
    send(reader, :answer)
    assert_receive {:DOWN, ^ref, :process, ^reader, _reason}, 5_000

    with_scoped_config(:tymeslot, :visitor_calendar_wait_ms, 30_000)
    view |> element(@retry) |> render_click()

    wait_until(fn ->
      Page.assigns(view).availability_status == :loaded and not has_element?(view, @retry)
    end)
  end
end
