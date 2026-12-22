defmodule TymeslotWeb.Live.Scheduling.SlowCalendarRetryTest do
  @moduledoc """
  A visitor whose host's calendar server is slow is told so with a way to try
  again, on every theme, and books once the read they started has finished.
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
      %{profile: profile} =
        BookingTestHelpers.seed_booking_account(
          unquote(theme.id),
          "slowcal#{unquote(theme.id)}",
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

      assert_receive {:reading, reader}
      ref = Process.monitor(reader)
      send(reader, :answer)
      assert_receive {:DOWN, ^ref, :process, ^reader, _reason}, 5_000

      with_scoped_config(:tymeslot, :visitor_calendar_wait_ms, 30_000)
      view |> element(@retry) |> render_click()

      wait_until(fn -> not has_element?(view, @retry) end)

      BookingDriver.pick_first_slot(view, [])
      assert %{selected_date: date, selected_time: time} = Page.assigns(view)
      assert is_binary(date) and is_binary(time)
      refute_received {:reading, _another}
    end
  end
end
