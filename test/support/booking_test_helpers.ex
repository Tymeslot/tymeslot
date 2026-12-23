defmodule Tymeslot.BookingTestHelpers do
  @moduledoc """
  Test helpers for booking flow navigation and common booking test
  operations. The walks go through `TymeslotWeb.BookingDriver`, which finds a
  page's controls by the markup contract alone, so they hold on every theme.
  """

  import ExUnit.Assertions
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Tymeslot.Factory

  alias Plug.Conn.Query
  alias Tymeslot.Test.ClockHelpers
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.BookingDriver.Page
  alias TymeslotWeb.Themes.Shared.LocalizationHelpers

  @endpoint TymeslotWeb.Endpoint

  # Quill's month arrows and its month label, for the Quill tests that ask
  # which month its grid shows; a walk moves any picker through the driver.
  @next_month "button[phx-click='next_month']"
  @prev_month "button[phx-click='prev_month']"
  @month_label ".calendar-month-label"

  @doc """
  Inserts a booking-ready organiser: profile, an active 30-minute meeting type,
  full-week availability with no minimum notice, and an active calendar
  integration (so the page is publicly ready). Returns
  `%{user: user, profile: profile}`.

  Freezes the clock first, unless the test froze it already (see
  `Tymeslot.Test.ClockHelpers.freeze_clock_unless_frozen/0`): the first free
  slot is then minutes away, and must still be free when the booking is
  submitted.
  """
  @spec seed_booking_account(String.t(), String.t(), String.t()) :: %{
          user: map(),
          profile: map()
        }
  def seed_booking_account(theme_id, username, timezone) do
    ClockHelpers.freeze_clock_unless_frozen()
    user = insert(:user)

    profile =
      insert(:profile,
        user: user,
        username: username,
        booking_theme: theme_id,
        timezone: timezone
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

    insert(:meeting_type, user: user, duration_minutes: 30, name: "Quick Chat", is_active: true)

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

    %{user: user, profile: profile}
  end

  @doc """
  A profile on `theme_id` that `navigate_to_booking_form/3` can book: open
  09:00 to 17:00 New York time every day, up to 30 days ahead, with no
  notice or buffer, and an active calendar.
  """
  @spec bookable_profile(struct(), String.t(), String.t()) :: struct()
  def bookable_profile(user, theme_id, username) do
    profile =
      insert(:profile,
        user: user,
        username: username,
        booking_theme: theme_id,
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
    profile
  end

  @doc """
  Navigates through the complete booking flow from profile page to booking form.

  This helper performs the following steps:
  1. Visits the profile page
  2. Selects the first meeting type
  3. Navigates to date/time selection
  4. Waits for availability to load
  5. Selects tomorrow's first free time
  6. Navigates to the booking form (or to the questions, when the meeting
     type asks some)

  Returns the LiveView at that step.

  ## Examples

      view = navigate_to_booking_form(conn, profile, event_type)
      # Now you can submit the booking form
  """
  @spec navigate_to_booking_form(Plug.Conn.t(), struct(), struct()) ::
          Phoenix.LiveViewTest.View.t()
  def navigate_to_booking_form(conn, profile, event_type),
    do: navigate_to_booking_form(conn, profile, event_type, [])

  @doc """
  As `navigate_to_booking_form/3`, with extra query params merged into the
  scheduling page URL.

  The reschedule journey needs `reschedule_meeting_uid` present from the first
  render: `LiveHelpers.Mount` reads it out of the params to set `is_rescheduling`,
  and without it the identical walk silently books a *new* meeting instead of
  moving the existing one.
  """
  @spec navigate_to_booking_form(Plug.Conn.t(), struct(), struct(), keyword() | list()) ::
          Phoenix.LiveViewTest.View.t()
  def navigate_to_booking_form(conn, profile, _event_type, query_params) do
    timezone = profile.timezone
    query = URI.encode_query([{"timezone", timezone} | Enum.to_list(query_params)])
    {:ok, view, _html} = live(conn, "/#{profile.username}?#{query}")

    walk_to_booking_form(view, timezone)
  end

  @doc """
  Walks an already-mounted scheduling view from the overview step through to
  the booking form, which is what `navigate_to_booking_form/4` does once it has
  mounted one of its own.

  Public because the flow can restart without a mount to hang off: "Schedule
  Another Meeting" returns the same LiveView to the overview step in place, and
  the walk that follows has to start from the view already on screen.

  `duration_slug` names the meeting type to book, defaulting to whichever the
  overview lists first (or the type the page chose itself, where it renders
  no choice). The time is tomorrow's first free one, never today's:
  today's times may already be past the cutoff.
  """
  @spec walk_to_booking_form(Phoenix.LiveViewTest.View.t(), String.t(), String.t() | nil) ::
          Phoenix.LiveViewTest.View.t()
  def walk_to_booking_form(view, timezone, duration_slug \\ nil) do
    BookingDriver.choose_meeting_type(view, duration_slug || first_meeting_type(view))
    BookingDriver.continue(view)
    walk_from_schedule_to_booking_form(view, timezone)
  end

  @doc """
  The second half of `walk_to_booking_form/3`: from the schedule step, picks
  tomorrow's first offered time and moves on to the booking form.

  Public for a page that opens on the schedule step, as `/:username/:slug`
  does, where there is no overview card to pick. On a screen that also asks
  for the details (Fixture Two) the form and the questions are already
  there, and nothing more is clicked.
  """
  @spec walk_from_schedule_to_booking_form(Phoenix.LiveViewTest.View.t(), String.t()) ::
          Phoenix.LiveViewTest.View.t()
  def walk_from_schedule_to_booking_form(view, timezone) do
    tomorrow =
      timezone |> DateTime.now!() |> DateTime.to_date() |> Date.add(1) |> Date.to_iso8601()

    _picked = BookingDriver.pick_first_slot(view, on: tomorrow)

    # A screen that picks the time and asks for the details shows the form,
    # with the questions above it, as soon as the time is picked: there is
    # no way on to take.
    unless has_element?(view, "form[data-fact='attendee'], [data-fact='answer']"),
      do: BookingDriver.continue(view)

    view
  end

  @doc """
  Runs the refresh an open booking page has waiting after a calendar message
  (`InfoHandlers.handle_calendar_events_updated/1`), without the wait that
  gathers a burst. Fails when none is waiting.
  """
  @spec run_calendar_refresh(Phoenix.LiveViewTest.View.t()) :: :ok
  def run_calendar_refresh(view) do
    timer = Page.assigns(view)[:calendar_refresh_timer_ref]

    unless is_reference(timer) and is_integer(Process.cancel_timer(timer)),
      do: flunk("the booking page has no calendar refresh waiting")

    send(view.pid, :refresh_availability)
    Page.sync(view)
  end

  @doc """
  The URL a booking page last patched itself to, which is what its address
  bar holds and so what a reconnect mounts again from
  (`TymeslotWeb.Themes.Shared.ChoicesInUrl`). Every patch is a message to the
  test process, so the last one drained is the current URL; fails when the
  page never patched.

  A patch reaches the test in two hops, the LiveView to the test's client
  proxy and the proxy on to the test, so both are synced before draining: a
  patch still in the proxy's mailbox would otherwise be missed and the URL
  before it returned.
  """
  @spec last_patched_url(Phoenix.LiveViewTest.View.t()) :: String.t()
  def last_patched_url(view) do
    Page.sync(view)
    _html = render(view)
    last_patched_url(view, nil)
  end

  @doc """
  Waits for the page to patch to a URL the given function accepts and returns
  it. For a change whose patch follows its assigns (a timezone switch decides
  the day afterwards), where `last_patched_url/1` would read the URL before
  that patch lands. Draining consumes patches, so it cannot simply be retried.
  """
  @spec await_patched_url(Phoenix.LiveViewTest.View.t(), (String.t() -> boolean()), timeout()) ::
          String.t()
  def await_patched_url(view, accept?, timeout \\ 1_000) do
    url = assert_patch(view, timeout)
    if accept?.(url), do: url, else: await_patched_url(view, accept?, timeout)
  end

  @doc """
  What a browser does when the socket drops while the details form is on
  screen: the page is mounted again from the address bar, and the form the
  old page held is sent back under the event the new page's form names for
  it. Returns the new page.

  `typed` is what the visitor typed into the form's own fields; the fields
  posting with it from elsewhere on the page (`form="booking-form"`) are read
  from the old page, and `tampered` overrides them.
  """
  @spec reconnect_booking_form(Phoenix.LiveViewTest.View.t(), map(), map()) ::
          Phoenix.LiveViewTest.View.t()
  def reconnect_booking_form(view, typed, tampered \\ %{}) do
    url = last_patched_url(view)
    held = fields_beside_booking_form(view)

    {:ok, view, _html} = live(build_conn(), url)
    form = view |> element("#booking-form") |> render() |> Floki.parse_fragment!()
    [event] = Floki.attribute(form, "phx-auto-recover")
    [target] = Floki.attribute(form, "phx-target")

    view
    |> with_target("[data-phx-component='#{target}']")
    |> render_change(event, held |> Map.merge(tampered) |> Map.put("booking", typed))

    Page.sync(view)
    view
  end

  defp fields_beside_booking_form(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.find("input[form='booking-form'][name]")
    |> Enum.map(fn input ->
      {input |> Floki.attribute("name") |> hd(),
       input |> Floki.attribute("value") |> List.first("")}
    end)
    |> Enum.reject(fn {name, _value} -> String.starts_with?(name, "booking[") end)
    |> URI.encode_query()
    |> Query.decode()
  end

  defp last_patched_url(view, last) do
    case next_patch(view) do
      nil -> last || flunk("the page never patched its URL")
      to -> last_patched_url(view, to)
    end
  end

  defp next_patch(view) do
    assert_patch(view, 0)
  rescue
    ArgumentError -> nil
  end

  # A page that chose the meeting type itself (an organiser's only type,
  # defaulted) renders no choice: the type it holds is the one to book.
  defp first_meeting_type(view) do
    case {BookingDriver.meeting_types(view), Page.assigns(view)[:selected_duration]} do
      {[slug | _rest], _held} -> slug
      {[], held} when is_binary(held) -> held
      {[], nil} -> flunk("Expected at least one meeting type card on the overview step")
    end
  end

  @doc """
  Brings `target_date` into the displayed range on whichever picker of days
  the rendered theme offers (Quill's month arrows, Rhythm's week arrows),
  through the markup contract (`BookingDriver.show_date/2`).
  """
  @spec advance_calendar_to(Phoenix.LiveViewTest.View.t(), Date.t()) :: :ok
  def advance_calendar_to(view, %Date{} = target_date),
    do: BookingDriver.show_date(view, Date.to_iso8601(target_date))

  @doc """
  Brings `date`'s month onto Quill's month grid, stepping one month towards
  `direction` (`:next` or `:prev`) only if the grid is not showing it already.

  The only way to move the month in a booking test. The schedule step opens on
  the first bookable day, so whether the grid still shows today's month depends
  on the hour and the day of the month the suite happens to run on; see
  `showing_month?/2` for what goes wrong when the step is computed instead.
  Two directions because two questions get asked: a walk towards a later date
  steps forward, and a test about today's own cell steps back to it.

  Asserts the month is on screen afterwards, so an overshoot or a step the
  wrong way fails here, by name, rather than as a five-second wait timeout
  further down.
  """
  @spec show_month(Phoenix.LiveViewTest.View.t(), Date.t(), :next | :prev) :: :ok
  def show_month(view, %Date{} = date, direction \\ :next) when direction in [:next, :prev] do
    unless showing_month?(view, date) do
      view |> element(month_arrow(direction)) |> render_click()
    end

    assert showing_month?(view, date),
           "expected the calendar to show #{Calendar.strftime(date, "%B %Y")} " <>
             "after at most one step #{direction}"

    :ok
  end

  defp month_arrow(:next), do: @next_month
  defp month_arrow(:prev), do: @prev_month

  @doc """
  Whether the month grid is currently displaying `date`'s month.

  Public because every booking walk needs this question answered, and answering
  it by arithmetic is wrong. The schedule step opens on the first bookable day,
  so on the last day of a month, once today's cutoff has passed, the grid is
  already showing the next month before any navigation happens. A guard written
  as `if target.month != today.month` then advances a calendar that has moved
  itself: either the arrow is disabled at the far edge of the booking window and
  the click raises, or it succeeds and overshoots, leaving the target behind.

  Quill's grid pads with the neighbouring month's days and disables them, so a
  rendered day cell proves nothing about which month is on screen. The month
  label does, which is what this reads.
  """
  @spec showing_month?(Phoenix.LiveViewTest.View.t(), Date.t()) :: boolean()
  def showing_month?(view, %Date{} = date) do
    has_element?(
      view,
      @month_label,
      LocalizationHelpers.get_month_year_display(date.year, date.month)
    )
  end
end
