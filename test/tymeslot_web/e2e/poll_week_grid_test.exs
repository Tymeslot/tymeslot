defmodule TymeslotWeb.E2E.PollWeekGridTest do
  @moduledoc """
  The poll form's week of times by keyboard and on a phone: Tab enters and
  leaves it in one press each, the arrow keys reach a time and Enter picks it,
  the tab stop survives the patch that follows, and a time is tall enough to
  hit. The `WeekGridKeys` hook moves the focus and the browser decides where
  Tab goes, so LiveViewTest sees none of it.
  """
  use TymeslotWeb.BrowserCase, async: false

  alias Tymeslot.TestMocks

  @moduletag :e2e
  @moduletag :polls
  @moduletag sync: :browser

  @grid "[data-testid='poll-availability-week']"
  @next_week "#{@grid} button[phx-value-to='next']"

  # WCAG 2.5.8, target size (minimum).
  @min_target 24

  setup do
    TestMocks.setup_calendar_mocks()
    :ok
  end

  test "a host picks a time with the keyboard alone", %{conn: conn} do
    conn = open_next_week(conn)
    [first | _rest] = cells = attrs(conn, "#{@grid} button[data-at]", "data-at")
    assert length(cells) == 168

    # Next week's button is the last stop before the grid.
    conn = conn |> focus(@next_week) |> press_key("Tab")
    assert focused_time(conn) == first

    conn = conn |> press_key("ArrowRight") |> press_key("ArrowDown") |> press_key("ArrowDown")
    # A row of seven days for each time: one day on, two times down.
    target = Enum.at(cells, 15)
    assert focused_time(conn) == target

    conn =
      conn
      |> press_key("Enter")
      |> assert_has("#{@grid} button[data-at='#{target}'][aria-pressed='true']")

    # The patch leaves the focus and the one tab stop on the time picked.
    assert focused_time(conn) == target
    assert attrs(conn, "#{@grid} button[data-at][tabindex='0']", "data-at") == [target]

    conn = press_key(conn, "Tab")
    assert focused_time(conn) == nil

    conn = press_key(conn, "Shift+Tab")
    assert focused_time(conn) == target

    conn = press_key(conn, "Shift+Tab")
    assert focused_time(conn) == nil
  end

  test "the tab stop moves to the new week's first time", %{conn: conn} do
    conn = open_next_week(conn)
    [first | _rest] = attrs(conn, "#{@grid} button[data-at]", "data-at")

    conn =
      conn
      |> focus("#{@grid} button[data-at='#{first}']")
      |> press_key("ArrowDown")
      |> click(@next_week)
      |> refute_has("#{@grid} button[data-at='#{first}']")

    [new_first | _rest] = attrs(conn, "#{@grid} button[data-at]", "data-at")
    assert attrs(conn, "#{@grid} button[data-at][tabindex='0']", "data-at") == [new_first]
  end

  test "a time is tall enough to hit on a phone", %{conn: conn} do
    conn = conn |> open_next_week() |> resize_to_mobile()

    assert [height, width] =
             evaluate_script(conn, """
             const boxes = [...document.querySelectorAll("#{@grid} button[data-at]")]
               .map((cell) => cell.getBoundingClientRect());
             return [Math.min(...boxes.map((b) => b.height)), Math.min(...boxes.map((b) => b.width))];
             """)

    assert height >= @min_target
    assert width >= @min_target
  end

  # Next week, so that no time in the grid is past whenever the test runs.
  defp open_next_week(conn) do
    {conn, user} = log_in_via_browser(conn)
    # Polls are offered once a calendar is connected.
    insert(:calendar_integration, user: user, is_active: true)

    conn =
      conn
      |> visit("/dashboard/polls")
      |> wait_for_live()
      |> click("button", "New poll")
      |> assert_has("#{@grid} button[data-at]")

    today = conn |> attrs("#{@grid} button[data-at]", "data-at") |> List.first()

    conn
    |> click(@next_week)
    |> refute_has("#{@grid} button[data-at='#{today}']")
  end

  defp focus(conn, selector),
    do: execute_script(conn, ~s|document.querySelector("#{selector}").focus();|)

  defp focused_time(conn),
    do:
      conn
      |> evaluate_script("return [document.activeElement.dataset.at ?? null];")
      |> List.first()
end
