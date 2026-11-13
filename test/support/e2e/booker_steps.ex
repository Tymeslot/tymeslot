defmodule TymeslotWeb.E2E.BookerSteps do
  @moduledoc """
  Browser steps through a booking page, for Wallaby tests of the booker's
  layout. They click the theme markup the layout tests care about; a test of
  the booking journey itself belongs in a LiveView test driven by
  `TymeslotWeb.BookingDriver`.
  """

  import Wallaby.Browser
  import Wallaby.Query

  alias Wallaby.Element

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
  @spec advance_to_schedule(Wallaby.Session.t()) :: Wallaby.Session.t()
  def advance_to_schedule(session) do
    session =
      session
      |> pick_first("[data-testid='duration-option']")
      |> assert_has(css("[data-fact='date'], [data-fact='time'], [data-fact='slot']", minimum: 1))

    # The Back the overflow checks are meant to prove: one that never
    # rendered would leave only the primary action to measure. A continuous
    # page (Folio) has no page to go back to. The schedule is showing, so
    # its wrapper is already there: `all/2` reads it once, where `has?/2`
    # would wait out the full timeout on every paged theme.
    if all(session, css(".journey--continuous")) == [],
      do: assert_has(session, css("[data-testid='back-step']")),
      else: session
  end

  @doc """
  Picks the first available day and then its first time, leaving the booker
  on the step that follows the schedule. A paged theme moves on through its
  Next; a theme that opens the details on the same page has no Next, and is
  left there. The times may sit below the fold, so the page's smooth
  scrolling is turned off first, for the reason `click_next_step/1` gives.
  """
  @spec pick_first_slot(Wallaby.Session.t()) :: Wallaby.Session.t()
  def pick_first_slot(session) do
    session =
      session
      |> execute_script("document.documentElement.style.scrollBehavior = 'auto';")
      |> pick_first("[data-testid='calendar-day']:not([disabled])")
      |> pick_first("[data-testid='time-slot']")

    # Whichever of the two shows up is the way on.
    details_open? =
      session
      |> find(css("[data-testid='next-step'], [data-testid='booking-form']", minimum: 1))
      |> Enum.any?(&(Element.attr(&1, "data-testid") == "booking-form"))

    if details_open?, do: session, else: click_next_step(session)
  end

  @doc """
  Fills the booking form with a valid name and email, submits it, and waits
  for the confirmation, clicking submit straight from the email field without
  waiting for the server to see the typed values.
  """
  @spec submit_booking_form(Wallaby.Session.t()) :: Wallaby.Session.t()
  def submit_booking_form(session) do
    session
    |> fill_booking_form()
    |> click_submit_booking()
    |> assert_has(css("[data-testid='confirmation-heading']"))
  end

  @doc """
  Fills the booking form's name and email (`email` defaults to
  `jane@example.com`), leaving the focus in the email field: a submit need not
  wait for the server to see the typed values.
  """
  @spec fill_booking_form(Wallaby.Session.t(), String.t()) :: Wallaby.Session.t()
  def fill_booking_form(session, email \\ "jane@example.com") do
    session
    |> assert_has(css("[data-testid='booking-form']"))
    |> fill_in(css("input[name='booking[name]']"), with: "Jane Doe")
    |> fill_in(css("input[name='booking[email]']"), with: email)
  end

  @doc "Clicks the booking form's submit button."
  @spec click_submit_booking(Wallaby.Session.t()) :: Wallaby.Session.t()
  def click_submit_booking(session) do
    click(session, css("[data-testid='submit-booking']"))
  end

  @doc """
  When the page carries an ALTCHA widget, waits until it reports `verified`;
  otherwise returns the session as it is.

  The widget loads on the first focus or input in its form, so call this
  after the form has been touched (on every shipped theme the details mount
  late, after a time is picked). The widget's root carries its state in
  `data-state`, which `assert_has/2` polls. The bare `<altcha-widget>` has no
  size until its script defines it, so both queries accept hidden elements.
  The widget is server-rendered with the form, so `all/2` checks for it once
  rather than waiting out the timeout on a page without one.
  """
  @spec wait_for_captcha(Wallaby.Session.t()) :: Wallaby.Session.t()
  def wait_for_captcha(session) do
    if all(session, css("altcha-widget", visible: :any)) == [] do
      session
    else
      assert_has(session, css("altcha-widget [data-state='verified']", visible: :any))
    end
  end

  @doc """
  Waits for at least one element matching `selector`, then clicks the first.
  """
  @spec pick_first(Wallaby.Session.t(), String.t()) :: Wallaby.Session.t()
  def pick_first(session, selector) do
    session
    |> assert_has(css(selector, minimum: 1))
    |> find(css(selector, count: :any))
    |> List.first()
    |> Element.click()

    session
  end

  @doc """
  Clicks the first day on offer, by its `data-fact`, whichever theme renders
  it.
  """
  @spec click_first_free_date(Wallaby.Session.t()) :: Wallaby.Session.t()
  def click_first_free_date(session) do
    session
    |> find(css("[data-fact='date']:not([disabled])", count: :any))
    |> List.first()
    |> Element.click()

    session
  end

  @doc """
  Clicks the first time on offer, a slot or a time by its `data-fact`.
  """
  @spec pick_first_free_slot(Wallaby.Session.t()) :: Wallaby.Session.t()
  def pick_first_free_slot(session) do
    session
    |> find(
      css("[data-fact='slot']:not([disabled]), [data-fact='time']:not([disabled])", count: :any)
    )
    |> List.first()
    |> Element.click()

    session
  end

  @doc """
  Clicks the first available day that is on screen. Quill shows a week strip
  instead of the month grid on narrow cards, so the month grid's days may be
  in the DOM but hidden.
  """
  @spec pick_first_visible_day(Wallaby.Session.t()) :: Wallaby.Session.t()
  def pick_first_visible_day(session) do
    execute_script(session, """
    const day = [...document.querySelectorAll(
      "[data-testid='calendar-day']:not([disabled]), .week-day-cell:not([disabled])"
    )].find((el) => el.offsetParent !== null);
    if (day) day.click();
    """)
  end

  @doc """
  Clicks Next.

  Picking a duration focuses its card, which turns on the booking pages'
  `html:focus-within { scroll-behavior: smooth }`. Where Next sits below the
  fold, chromedriver scrolls it into view and clicks before the animated scroll
  arrives, so the click misses. An inline style on `<html>` makes that scroll
  instant for this page without touching the stylesheet.
  """
  @spec click_next_step(Wallaby.Session.t()) :: Wallaby.Session.t()
  def click_next_step(session) do
    session
    |> execute_script("document.documentElement.style.scrollBehavior = 'auto';")
    |> click(css("[data-testid='next-step']"))
  end

  @doc """
  Marks the page as embedded, as `iframe_embed.js` does inside the iframe.
  Setting the attribute on a top-level page exercises the embedded layout rules
  without the embed token and parent-origin handshake.
  """
  @spec mark_embedded(Wallaby.Session.t()) :: Wallaby.Session.t()
  def mark_embedded(session) do
    execute_script(session, "document.documentElement.setAttribute('data-embedded', '');")
  end
end
