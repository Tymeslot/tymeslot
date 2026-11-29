defmodule TymeslotWeb.E2E.BookerSteps do
  @moduledoc """
  Browser steps through a booking page, for browser tests of the booker's
  layout. They click the theme markup the layout tests care about; a test of
  the booking journey itself belongs in a LiveView test driven by
  `TymeslotWeb.BookingDriver`.
  """

  import PhoenixTest
  import PhoenixTest.Playwright, only: [click: 2]

  import TymeslotWeb.E2EHelpers,
    only: [attrs: 3, execute_script: 2, fill_field: 3, mouse_move: 2, present?: 2]

  alias PhoenixTest.Playwright

  @doc """
  Walks the overview to the schedule. Choosing a meeting type is the way on
  (no shipped theme has an overview Next): on a paged theme it shows the
  schedule step; on a continuous page (Folio) it opens the calendar below.
  Either way a day, a time or a slot to pick shows: at its narrowest Quill
  hides the month grid that carries the days' marks and shows the landed
  day's times.

  This is the only entry path that renders the Back button, and so the only one
  that produces the full two-button actions row: a direct booking link sets
  `entered_via_overview: false`, because there is no overview to go back to.
  It is also the journey an embedded booker actually takes.

  Short-viewport tests deliberately deep-link instead. Below roughly 250px of
  usable height the overview's own primary action sits past the end of a page
  that doesn't scroll, so it can't be clicked: a limit of the overview, not of
  the schedule layout those tests guard.
  """
  @spec advance_to_schedule(Playwright.t()) :: Playwright.t()
  def advance_to_schedule(conn) do
    conn =
      conn
      |> pick_first("[data-testid='duration-option']")
      |> assert_has("[data-fact='date'], [data-fact='time'], [data-fact='slot']")

    # The Back the overflow checks are meant to prove: one that never
    # rendered would leave only the primary action to measure. A continuous
    # page (Folio) has no page to go back to.
    if present?(conn, ".journey--continuous"),
      do: conn,
      else: assert_has(conn, "[data-testid='back-step']")
  end

  @doc """
  Picks the first available day and then its first time, leaving the booker
  on the step that follows the schedule. The time is clicked only once the
  day shows as chosen: until then the times on screen may still be the
  landed day's.
  """
  @spec pick_first_slot(Playwright.t()) :: Playwright.t()
  def pick_first_slot(conn) do
    day = "[data-testid='calendar-day']"

    [date | _later] =
      conn
      |> assert_has("#{day}:not([disabled])")
      |> attrs("#{day}:not([disabled])", "data-value")

    conn
    |> click("#{day}[data-value='#{date}']")
    |> assert_has("#{day}[data-value='#{date}'][aria-pressed='true']")
    |> pick_first("[data-testid='time-slot']")
    |> click_next_step()
  end

  @doc """
  Fills the booking form with a valid name and email, submits it, and waits
  for the confirmation, clicking submit straight from the email field without
  waiting for the server to see the typed values.
  """
  @spec submit_booking_form(Playwright.t()) :: Playwright.t()
  def submit_booking_form(conn) do
    conn
    |> assert_has("[data-testid='booking-form']")
    |> fill_field("input[name='booking[name]']", "Jane Doe")
    |> fill_field("input[name='booking[email]']", "jane@example.com")
    |> click("[data-testid='submit-booking']")
    |> assert_has("[data-testid='confirmation-heading']")
  end

  @doc """
  Waits for at least one visible element matching `selector`, then clicks
  the first. The pointer is moved to the window's corner first: left where
  the last pick was, it can rest on the edge of the target once the page has
  scrolled, and a slot's hover lift then moves the slot off the pointer and
  back without end, so the click never finds it still.
  """
  @spec pick_first(Playwright.t(), String.t()) :: Playwright.t()
  def pick_first(conn, selector) do
    conn
    |> assert_has(selector)
    |> mouse_move({0, 0})
    |> click("css=#{selector} >> visible=true >> nth=0")
  end

  @doc """
  Clicks the first day on offer, by its `data-fact`, whichever theme renders
  it.
  """
  @spec click_first_free_date(Playwright.t()) :: Playwright.t()
  def click_first_free_date(conn) do
    pick_first(conn, "[data-fact='date']:not([disabled])")
  end

  @doc """
  Clicks the first time on offer, a slot or a time by its `data-fact`.
  """
  @spec pick_first_free_slot(Playwright.t()) :: Playwright.t()
  def pick_first_free_slot(conn) do
    pick_first(conn, "[data-fact='slot']:not([disabled]), [data-fact='time']:not([disabled])")
  end

  @doc """
  Clicks the first available day that is on screen. Quill shows a week strip
  instead of the month grid on narrow cards, so the month grid's days may be
  in the DOM but hidden.
  """
  @spec pick_first_visible_day(Playwright.t()) :: Playwright.t()
  def pick_first_visible_day(conn) do
    execute_script(conn, """
    const day = [...document.querySelectorAll(
      "[data-testid='calendar-day']:not([disabled]), .week-day-cell:not([disabled])"
    )].find((el) => el.offsetParent !== null);
    if (day) day.click();
    """)
  end

  @doc """
  Clicks Next.

  Picking a duration focuses its card, which turns on the booking pages'
  `html:focus-within { scroll-behavior: smooth }`. Playwright scrolls a target
  below the fold into view and clicks only once it has stopped moving, so
  under smooth scrolling every such click waits out the animation. An inline
  style on `<html>` makes the scroll instant for this page without touching
  the stylesheet.
  """
  @spec click_next_step(Playwright.t()) :: Playwright.t()
  def click_next_step(conn) do
    conn
    |> execute_script("document.documentElement.style.scrollBehavior = 'auto';")
    |> click("[data-testid='next-step']")
  end

  @doc """
  Marks the page as embedded, as `iframe_embed.js` does inside the iframe.
  Setting the attribute on a top-level page exercises the embedded layout rules
  without the embed token and parent-origin handshake.
  """
  @spec mark_embedded(Playwright.t()) :: Playwright.t()
  def mark_embedded(conn) do
    execute_script(conn, "document.documentElement.setAttribute('data-embedded', '');")
  end
end
