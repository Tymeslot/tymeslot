defmodule TymeslotWeb.Live.Scheduling.CalendarRefreshTest do
  @moduledoc """
  An open booking page while the host's calendar syncs: both messages a sync
  sends refresh the chosen day's times in place, on every shipped theme. The
  times stay on show, one that has become busy goes, and the visitor's
  choice goes only with it, with a notice where the details close with it.

  The refresh waits out a delay that gathers a burst; `run_calendar_refresh/1`
  ends the wait.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :scheduling
  @moduletag :themes
  @moduletag :integration

  import Mox

  import Tymeslot.BookingTestHelpers,
    only: [run_calendar_refresh: 1, seed_booking_account: 3]

  alias Phoenix.PubSub
  alias Tymeslot.Availability.Cache
  alias Tymeslot.CalendarMock
  alias Tymeslot.Clock
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.BookingDriver.Page
  alias TymeslotWeb.ThemeTestMatrix

  @timezone "Etc/UTC"
  @time "[data-fact='time']"

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    TestMocks.setup_subscription_mocks()

    stub(CalendarMock, :get_booking_integration_info, fn _user_id -> {:error, :no_integration} end)

    host_calendar({:ok, []})
    :ok
  end

  for theme <- ThemeTestMatrix.all(),
      message <- [:calendar_events_updated, :calendar_sync_complete] do
    @tag theme: theme
    @tag message: message
    test "#{theme.name}: #{message} keeps the day's times on show, less one now busy", %{
      conn: conn,
      theme: theme,
      message: message
    } do
      %{view: view, user: user, day: day} = open_day(conn, theme)
      assert "9:00 AM" in shown_times(view)

      host_calendar({:ok, [busy(day, ~T[09:00:00], ~T[10:00:00])]})
      sync_calendar(user, message)
      run_calendar_refresh(view)

      refute "9:00 AM" in shown_times(view)
      assert "10:00 AM" in shown_times(view)
      refute render(view) =~ "This date is fully booked"
    end
  end

  # The themes whose page can go back to the overview; on Folio's one
  # continuous page the calendar never leaves the screen.
  for theme <- ThemeTestMatrix.all_where(&(&1.key != :folio)) do
    @tag theme: theme
    test "#{theme.name}: a visitor back on the overview returns to the day's current times", %{
      conn: conn,
      theme: theme
    } do
      %{view: view, user: user, day: day} = open_day(conn, theme)
      BookingDriver.back(view)
      refute BookingDriver.shows_picker?(view)

      host_calendar({:ok, [busy(day, ~T[09:00:00], ~T[10:00:00])]})
      sync_calendar(user)
      run_calendar_refresh(view)

      choose_type(view)
      BookingDriver.load(view)

      assert Page.assigns(view).selected_date == day
      refute "9:00 AM" in shown_times(view)
      assert "10:00 AM" in shown_times(view)
      refute render(view) =~ "This date is fully booked"
    end
  end

  describe "the chosen time" do
    setup %{conn: conn} do
      page = open_day(conn, ThemeTestMatrix.fetch!("1"))
      BookingDriver.pick_time(page.view, "9:00 AM")
      page
    end

    test "stays chosen while it is still offered", %{view: view, user: user, day: day} do
      host_calendar({:ok, [busy(day, ~T[10:00:00], ~T[11:00:00])]})
      sync_calendar(user)
      run_calendar_refresh(view)

      assert Page.assigns(view).selected_time == "9:00 AM"
      refute "10:00 AM" in shown_times(view)
    end

    test "is dropped, and the way on closed, once it is taken", ctx do
      %{view: view, user: user, day: day} = ctx
      host_calendar({:ok, [busy(day, ~T[09:00:00], ~T[10:00:00])]})
      sync_calendar(user)
      run_calendar_refresh(view)

      assert Page.assigns(view).selected_time == nil
      assert has_element?(view, "[data-testid='next-step'][disabled]")
      # Still at the times, the visitor sees it go: no notice over them.
      assert Page.assigns(view).flash == %{}
    end

    test "stays with the times on show when the calendar cannot be read", ctx do
      %{view: view, user: user} = ctx
      before = shown_times(view)

      host_calendar({:error, :all_calendars_unavailable})
      sync_calendar(user)
      run_calendar_refresh(view)

      assert Page.assigns(view).selected_time == "9:00 AM"
      assert shown_times(view) == before
      assert Page.assigns(view).calendar_error == nil
    end

    test "is kept by a visitor who has moved on to the details", ctx do
      %{view: view, user: user, day: day} = ctx
      sync_calendar(user)
      Page.sync(view)

      # Moved on between the sync and the refresh it asked for.
      BookingDriver.continue(view)
      host_calendar({:ok, [busy(day, ~T[09:00:00], ~T[10:00:00])]})
      Cache.invalidate_for_user(user.id)
      run_calendar_refresh(view)

      assert %{current_state: :booking, selected_time: "9:00 AM"} = Page.assigns(view)
    end
  end

  # Paper opens the details below the picker as a time is picked, so they
  # close when the time goes, whatever was typed.
  describe "a page that holds the details beside the times" do
    setup %{conn: conn} do
      open_day(conn, ThemeTestMatrix.fetch!("3"))
    end

    test "says why the details closed once the chosen time is taken", ctx do
      %{view: view, user: user, day: day} = ctx
      BookingDriver.pick_time(view, "9:00 AM")
      assert has_element?(view, "form[data-fact='attendee']")

      host_calendar({:ok, [busy(day, ~T[09:00:00], ~T[10:00:00])]})
      sync_calendar(user)
      run_calendar_refresh(view)

      refute has_element?(view, "form[data-fact='attendee']")
      assert has_element?(view, "[role='alert']", "That time was just booked. Choose another.")
    end

    test "says nothing while the chosen time is still offered", ctx do
      %{view: view, user: user, day: day} = ctx
      BookingDriver.pick_time(view, "9:00 AM")

      host_calendar({:ok, [busy(day, ~T[10:00:00], ~T[11:00:00])]})
      sync_calendar(user)
      run_calendar_refresh(view)

      assert has_element?(view, "form[data-fact='attendee']")
      assert Page.assigns(view).flash == %{}
    end

    test "says nothing when a time goes that was never chosen", ctx do
      %{view: view, user: user, day: day} = ctx
      host_calendar({:ok, [busy(day, ~T[09:00:00], ~T[10:00:00])]})
      sync_calendar(user)
      run_calendar_refresh(view)

      refute "9:00 AM" in shown_times(view)
      assert Page.assigns(view).flash == %{}
    end
  end

  describe "a burst of messages" do
    test "is one refresh, which shows what changed after the first", %{conn: conn} do
      %{view: view, user: user, day: day} = open_day(conn, ThemeTestMatrix.fetch!("1"))

      sync_calendar(user, :calendar_events_updated)
      Page.sync(view)
      timer = Page.assigns(view).calendar_refresh_timer_ref
      assert Process.read_timer(timer)

      host_calendar({:ok, [busy(day, ~T[09:00:00], ~T[10:00:00])]})
      sync_calendar(user, :calendar_sync_complete)
      Page.sync(view)

      assert Page.assigns(view).calendar_refresh_timer_ref == timer
      assert "9:00 AM" in shown_times(view)

      run_calendar_refresh(view)
      refute "9:00 AM" in shown_times(view)

      # A message after the refresh asks for another.
      host_calendar({:ok, [busy(day, ~T[09:00:00], ~T[11:00:00])]})
      sync_calendar(user, :calendar_events_updated)
      run_calendar_refresh(view)
      refute "10:00 AM" in shown_times(view)
      assert "11:00 AM" in shown_times(view)
    end

    test "refreshes the day on show when it ends, not the one it began on", %{conn: conn} do
      %{view: view, user: user, day: day} = open_day(conn, ThemeTestMatrix.fetch!("1"))
      sync_calendar(user)
      Page.sync(view)

      next_day = day |> Date.from_iso8601!() |> Date.add(1) |> Date.to_iso8601()
      pick_day(view, next_day)

      host_calendar({:ok, [busy(next_day, ~T[09:00:00], ~T[10:00:00])]})
      Cache.invalidate_for_user(user.id)
      run_calendar_refresh(view)

      assert Page.assigns(view).selected_date == next_day
      refute "9:00 AM" in shown_times(view)
      assert "10:00 AM" in shown_times(view)
    end
  end

  # The page with its only meeting type and a day of free times chosen: the
  # day after tomorrow, so no time on it is past whatever the hour.
  defp open_day(conn, theme) do
    %{user: user, profile: profile} =
      seed_booking_account(
        theme.id,
        "refresh-#{theme.slug}-#{System.unique_integer([:positive])}",
        @timezone
      )

    {:ok, view, _html} =
      live(conn, "/#{profile.username}?#{URI.encode_query(%{"timezone" => @timezone})}")

    choose_type(view)
    BookingDriver.load(view)

    day = Clock.utc_today() |> Date.add(2) |> Date.to_iso8601()
    pick_day(view, day)

    %{view: view, user: user, day: day}
  end

  defp pick_day(view, day) do
    BookingDriver.pick_date(view, day)
    Page.wait(fn -> has_element?(view, @time) end, "the day's times never came up")
  end

  defp choose_type(view) do
    BookingDriver.choose_meeting_type(view, List.first(BookingDriver.meeting_types(view)))
    BookingDriver.continue(view)
  end

  defp shown_times(view), do: Page.attribute(view, @time, "data-value")

  defp host_calendar(answer),
    do: stub(CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end -> answer end)

  # A sync drops the host's cached events before it tells open pages.
  defp sync_calendar(user, message \\ :calendar_sync_complete) do
    Cache.invalidate_for_user(user.id)
    payload = if message == :calendar_events_updated, do: [], else: 1
    PubSub.broadcast(Tymeslot.PubSub, "calendar_events:#{user.id}", {message, user.id, payload})
  end

  defp busy(iso, from, to) do
    date = Date.from_iso8601!(iso)

    %{
      uid: "busy-#{iso}",
      start_time: DateTime.new!(date, from, @timezone),
      end_time: DateTime.new!(date, to, @timezone),
      status: :confirmed,
      transparency: "opaque",
      summary: "Busy"
    }
  end
end
