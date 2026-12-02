defmodule TymeslotWeb.E2E.BookerSteps do
  @moduledoc """
  Browser steps through a booking page, for browser tests of the booker's
  layout. They click the theme markup the layout tests care about; a test of
  the booking journey itself belongs in a LiveView test driven by
  `TymeslotWeb.BookingDriver`.
  """

  import PhoenixTest
  import PhoenixTest.Playwright, only: [click: 2, type: 3]

  import TymeslotWeb.E2EHelpers, only: [attrs: 4, execute_script: 2, present?: 2]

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
  Picks the first available day on screen and then its first time, leaving
  the booker on the step that follows the schedule. The time is clicked only
  once the day shows as chosen: until then the times on screen may still be
  the landed day's.
  """
  @spec pick_first_slot(Playwright.t()) :: Playwright.t()
  def pick_first_slot(conn) do
    day = "[data-testid='calendar-day']"

    [date | _later] =
      conn
      |> assert_has("#{day}:not([disabled])")
      |> attrs("#{day}:not([disabled])", "data-value", visible: true)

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
    |> type("input[name='booking[name]']", "Jane Doe")
    |> type("input[name='booking[email]']", "jane@example.com")
    |> click("[data-testid='submit-booking']")
    |> assert_has("[data-testid='confirmation-heading']")
  end

  @doc """
  Waits for at least one visible element matching `selector`, then clicks
  the first.
  """
  @spec pick_first(Playwright.t(), String.t()) :: Playwright.t()
  def pick_first(conn, selector) do
    conn
    |> assert_has(selector)
    |> click("css=#{selector} >> visible=true >> nth=0")
  end

  @doc """
  Clicks the first day on offer, by its `data-fact`, whichever theme renders
  it, and waits for the server to take the click.

  Until then the times on screen may be the landed day's, even when the day
  clicked is the landed day: the reply swaps them for the loading notice
  before the chosen day's times arrive, so a time found before it is gone
  after it.
  """
  @spec click_first_free_date(Playwright.t()) :: Playwright.t()
  def click_first_free_date(conn) do
    conn
    |> pick_first("[data-fact='date']:not([disabled])")
    |> refute_has(".phx-click-loading")
  end

  @doc """
  Clicks the first time on offer, a slot or a time by its `data-fact`.
  """
  @spec pick_first_free_slot(Playwright.t()) :: Playwright.t()
  def pick_first_free_slot(conn) do
    pick_first(conn, "[data-fact='slot']:not([disabled]), [data-fact='time']:not([disabled])")
  end

  @doc """
  Clicks the first day on offer that is on screen, on a theme whose schedule
  has days to pick; a theme that lays out its times without one is left as
  it is. Quill's narrow card keeps its month grid in the DOM, hidden behind a
  week strip, so only a day the page shows counts.
  """
  @spec pick_first_visible_day(Playwright.t()) :: Playwright.t()
  def pick_first_visible_day(conn) do
    if present?(conn, "[data-fact='date']:not([disabled])"),
      do: click_first_free_date(conn),
      else: conn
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
