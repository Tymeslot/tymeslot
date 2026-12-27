defmodule TymeslotWeb.Live.Scheduling.FixedDatesBookingPageTest do
  @moduledoc """
  A fixed-date group type on its public booking page, on every shipped
  theme (`ThemeTestMatrix.all/0`; the session list is drawn by the shipped
  themes' schedule steps): the list of its planned sessions, a guest booked
  onto one chosen through it, a closed, full or past session that cannot
  be booked, and sessions the type's notice or booking window would put
  out of reach, which stay bookable.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :integration
  @moduletag :scheduling
  @moduletag :live

  import Ecto.Query, only: [from: 2]
  import Mox
  import Tymeslot.Factory

  alias Tymeslot.Availability.Cache
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.BookingDriver.Page
  alias TymeslotWeb.ThemeTestMatrix

  # The session list is the shared `SessionList` component, the same markup
  # on every theme; the rest of the walk goes through `BookingDriver`.
  @entry "[data-testid='session-entry']"
  @date "[data-fact='date']:not([data-alternate])"
  @time "[data-fact='time']"
  @attendee %{name: "Ada Guest", email: "ada@example.com", message: ""}

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    TestMocks.setup_all_mocks()

    %{user: insert(:user)}
  end

  # No availability schedule at all: a fixed-date type is offered from its
  # sessions alone.
  defp setup_page(user, theme, type_attrs \\ []) do
    profile =
      insert(:profile,
        user: user,
        username: "event-#{theme}-#{System.unique_integer([:positive])}",
        booking_theme: theme,
        timezone: "Etc/UTC"
      )

    insert(:calendar_integration, user: user, is_active: true)
    venue = insert(:venue, user: user, name: "Main Hall")

    meeting_type =
      insert(
        :meeting_type,
        Keyword.merge(
          [
            user: user,
            name: "Introduction to X",
            duration_minutes: 90,
            is_active: true,
            max_participants: 20,
            fixed_dates: true,
            locations: [in_person_location([venue])]
          ],
          type_attrs
        )
      )

    {profile, meeting_type}
  end

  defp in_days(days, time),
    do: Date.utc_today() |> Date.add(days) |> DateTime.new!(time, "Etc/UTC")

  defp open(profile, params \\ %{}) do
    query = URI.encode_query(Map.merge(%{"timezone" => "Etc/UTC"}, params))
    live(build_conn(), "/#{profile.username}/introduction-to-x?#{query}")
  end

  defp plan(meeting_type, days) do
    {:ok, _session} =
      PlannedSessions.add(meeting_type, meeting_type.user_id, in_days(days, ~T[18:00:00]))

    days |> in_days(~T[18:00:00]) |> DateTime.to_date()
  end

  # What the calendar shows once its month has loaded: the day selected, and
  # whether that day's month is the one on screen.
  defp assert_opened_on(view, date) do
    iso = Date.to_iso8601(date)

    wait_until(fn ->
      assigns = Page.assigns(view)
      assigns.availability_status == :loaded and assigns.selected_date == iso
    end)

    assigns = Page.assigns(view)
    assert {assigns.current_year, assigns.current_month} == {date.year, date.month}
    assert has_element?(view, "#{@date}[data-value='#{iso}']")
  end

  # The type is 90 minutes long, which a date of another length must not say.
  defp refute_type_length(view), do: refute(render(view) =~ ~r/1 hour 30 minutes|90 min/)

  defp age(session, field, value) do
    Repo.update_all(
      from(m in MeetingSchema, where: m.id == ^session.id),
      set: [{field, value}]
    )

    Cache.invalidate_for_user(session.organizer_user_id)
  end

  for %{id: theme, name: name} <- ThemeTestMatrix.all() do
    describe name do
      @tag :capture_log
      test "lists the sessions with their seats and registration close", %{user: user} do
        {profile, meeting_type} = setup_page(user, unquote(theme))
        starts_at = in_days(3, ~T[18:00:00])

        {:ok, _session} =
          PlannedSessions.add(meeting_type, meeting_type.user_id, starts_at,
            registration_closes_at: DateTime.add(starts_at, -86_400)
          )

        {:ok, view, _html} = open(profile)

        wait_until(fn -> has_element?(view, @entry) end)

        html = render(view)
        assert html =~ "Dates"
        # The type's spots display, here its default traffic light.
        assert has_element?(view, "#{@entry} [data-testid='seat-badge']", "Plenty left")
        assert has_element?(view, @entry, "Registration until")
      end

      @tag :capture_log
      test "books a guest onto a planned session chosen from the list", %{user: user} do
        {profile, meeting_type} =
          setup_page(user, unquote(theme), max_participants: 3, last_spots_threshold: 5)

        starts_at = in_days(3, ~T[18:00:00])
        {:ok, session} = PlannedSessions.add(meeting_type, meeting_type.user_id, starts_at)

        {:ok, view, _html} = open(profile)
        wait_until(fn -> has_element?(view, @entry) end)
        assert has_element?(view, @entry, "3 spots left")

        view |> element(@entry) |> render_click()
        BookingDriver.pick_time(view, "6:00 PM")

        # A screen that asks for the details beside the time (Paper's) shows
        # the form as soon as the time is picked: there is no way on to take.
        unless has_element?(view, "form[data-fact='attendee']"), do: BookingDriver.continue(view)

        BookingDriver.submit(view, @attendee)

        wait_until(fn -> has_element?(view, "[data-intent='restart']") end)

        # The booking joined the host's session rather than making a meeting of its own.
        assert [%{email: "ada@example.com", name: "Ada Guest"}] = live_participants(session)
        assert PlannedSessions.participant_count(session) == 1
        assert [%{id: id}] = PlannedSessions.list(meeting_type)
        assert id == session.id

        Cache.invalidate_for_user(meeting_type.user_id)
        {:ok, view, _html} = open(profile)
        wait_until(fn -> has_element?(view, @entry) end)
        assert has_element?(view, @entry, "2 spots left")
      end

      @tag :capture_log
      test "shows a date's own length wherever the booker reads one", %{user: user} do
        {profile, meeting_type} = setup_page(user, unquote(theme))

        {:ok, _session} =
          PlannedSessions.add(meeting_type, meeting_type.user_id, in_days(3, ~T[21:00:00]),
            duration_minutes: 240
          )

        {:ok, view, _html} = open(profile)
        wait_until(fn -> has_element?(view, @entry) end)
        assert has_element?(view, @entry, "01:00 AM")
        refute_type_length(view)

        view |> element(@entry) |> render_click()
        BookingDriver.pick_time(view, "9:00 PM")
        unless has_element?(view, "form[data-fact='attendee']"), do: BookingDriver.continue(view)
        assert has_element?(view, "[data-testid='booking-next-day-end']", "Ends 01:00 AM")
        refute_type_length(view)

        BookingDriver.submit(view, @attendee)
        wait_until(fn -> has_element?(view, "[data-intent='restart']") end)
        assert render(view) =~ ~r/4 hours|240 min/
        refute_type_length(view)
      end

      @tag :capture_log
      test "a length changed while the form is open sends the visitor back to the dates", %{
        user: user
      } do
        {profile, meeting_type} = setup_page(user, unquote(theme))
        {view, session} = open_form(profile, meeting_type)

        {:ok, _longer} =
          PlannedSessions.move(session, user.id, session.start_time, nil, duration_minutes: 120)

        assert_sent_back(view, "08:00 PM")
        assert live_participants(session) == []

        BookingDriver.pick_time(view, "6:00 PM")
        unless has_element?(view, "form[data-fact='attendee']"), do: BookingDriver.continue(view)
        BookingDriver.submit(view, @attendee)
        wait_until(fn -> has_element?(view, "[data-intent='restart']") end)
        assert render(view) =~ ~r/2 hours|120 min/
        assert [%{email: "ada@example.com"}] = live_participants(session)
      end

      # The page is not told of the change, as when its connection dropped.
      @tag :capture_log
      test "a form showing an outdated length books nothing", %{user: user} do
        {profile, meeting_type} = setup_page(user, unquote(theme))
        {view, session} = open_form(profile, meeting_type)
        age(session, :end_time, in_days(3, ~T[20:00:00]))

        BookingDriver.submit(view, @attendee)

        assert_sent_back(view, "08:00 PM")
        assert live_participants(session) == []
      end

      @tag :capture_log
      test "a session whose registration has closed cannot be booked", %{user: user} do
        {profile, meeting_type} = setup_page(user, unquote(theme))

        {:ok, session} =
          PlannedSessions.add(meeting_type, meeting_type.user_id, in_days(3, ~T[18:00:00]))

        age(session, :registration_closes_at, DateTime.add(DateTime.utc_now(), -60, :second))

        {:ok, view, _html} = open(profile)

        wait_until(fn -> has_element?(view, @entry) end)
        assert has_element?(view, "#{@entry}[disabled]")
        assert has_element?(view, "[data-testid='sessions-closed']", "Registration is closed.")
        assert_nothing_to_book(view)
      end

      @tag :capture_log
      test "a full session cannot be booked", %{user: user} do
        {profile, meeting_type} = setup_page(user, unquote(theme), max_participants: 2)

        {:ok, session} =
          PlannedSessions.add(meeting_type, meeting_type.user_id, in_days(3, ~T[18:00:00]))

        meeting = Repo.get!(MeetingSchema, session.id)
        insert_list(2, :participant, meeting: meeting)

        {:ok, view, _html} = open(profile)

        wait_until(fn -> has_element?(view, @entry) end)
        assert has_element?(view, "#{@entry}[disabled]")
        # Registration is still open: the date is full, not closed.
        assert has_element?(view, "[data-testid='sessions-full']", "All dates are fully booked.")
        refute render(view) =~ "Registration is closed."
        assert_nothing_to_book(view)
      end

      @tag :capture_log
      test "a session in a later month takes the calendar to that month", %{user: user} do
        {profile, meeting_type} = setup_page(user, unquote(theme))

        # 32 days apart, so always in different months.
        for days <- [3, 35] do
          {:ok, _session} =
            PlannedSessions.add(meeting_type, meeting_type.user_id, in_days(days, ~T[18:00:00]))
        end

        later = Date.utc_today() |> Date.add(35) |> Date.to_iso8601()

        {:ok, view, _html} = open(profile)
        wait_until(fn -> has_element?(view, "#{@entry}[phx-value-date='#{later}']") end)
        refute has_element?(view, "#{@date}[data-value='#{later}']")

        view |> element("#{@entry}[phx-value-date='#{later}']") |> render_click()

        wait_until(fn -> has_element?(view, "#{@date}[data-value='#{later}']") end)
        # The day's own time is offered, so the booking carries on from there.
        BookingDriver.pick_time(view, "6:00 PM")
      end

      @tag :capture_log
      test "a link to a session inside the type's notice opens it, and books it", %{user: user} do
        {profile, meeting_type} =
          setup_page(user, unquote(theme), min_advance_hours: 336)

        soon = plan(meeting_type, 3)
        plan(meeting_type, 40)

        {:ok, view, _html} =
          open(profile, %{"date" => Date.to_iso8601(soon), "time" => "6:00 PM"})

        assert_opened_on(view, soon)
        assert Page.assigns(view).selected_time == "6:00 PM"

        unless has_element?(view, "form[data-fact='attendee']"), do: BookingDriver.continue(view)
        BookingDriver.submit(view, @attendee)
        wait_until(fn -> has_element?(view, "[data-intent='restart']") end)

        assert [%{start_time: first} = session, _later] = PlannedSessions.list(meeting_type)
        assert DateTime.to_date(first) == soon
        assert [%{email: "ada@example.com"}] = live_participants(session)
      end

      @tag :capture_log
      test "the plain page opens on the first session inside the notice", %{user: user} do
        {profile, meeting_type} = setup_page(user, unquote(theme))

        # The notice of the schedule the type inherits it from.
        insert(:availability_schedule, profile: profile, is_default: true, min_advance_hours: 336)

        soon = plan(meeting_type, 3)
        plan(meeting_type, 40)

        {:ok, view, _html} = open(profile)
        assert_opened_on(view, soon)

        # Another time zone keeps it, as no notice rules it out there either.
        send(view.pid, {:step_event, step(view), :change_timezone, "America/New_York"})
        wait_until(fn -> Page.assigns(view).user_timezone == "America/New_York" end)
        assert_opened_on(view, soon)
      end

      @tag :capture_log
      test "sessions past a short booking window are linked to and picked", %{user: user} do
        {profile, meeting_type} =
          setup_page(user, unquote(theme), advance_booking_days: 7)

        soon = plan(meeting_type, 3)
        later = plan(meeting_type, 40)

        {:ok, view, _html} = open(profile, %{"date" => Date.to_iso8601(later)})
        assert_opened_on(view, later)

        {:ok, view, _html} = open(profile)
        assert_opened_on(view, soon)

        view
        |> element("#{@entry}[phx-value-date='#{later}']")
        |> render_click()

        assert_opened_on(view, later)
        BookingDriver.pick_time(view, "6:00 PM")
      end

      @tag :capture_log
      test "opens on the only session, however far ahead it is", %{user: user} do
        {profile, meeting_type} = setup_page(user, unquote(theme))
        far = plan(meeting_type, 200)

        {:ok, view, _html} = open(profile)
        assert_opened_on(view, far)
      end

      @tag :capture_log
      test "a link to a day already past opens the first session instead", %{user: user} do
        {profile, meeting_type} = setup_page(user, unquote(theme))
        soon = plan(meeting_type, 3)
        yesterday = Date.add(Date.utc_today(), -1)

        {:ok, view, _html} = open(profile, %{"date" => Date.to_iso8601(yesterday)})
        assert_opened_on(view, soon)
      end

      @tag :capture_log
      test "says the event has ended once its sessions are over", %{user: user} do
        {profile, meeting_type} = setup_page(user, unquote(theme))

        {:ok, session} =
          PlannedSessions.add(meeting_type, meeting_type.user_id, in_days(3, ~T[18:00:00]))

        past = DateTime.add(DateTime.utc_now(), -86_400, :second)
        age(session, :start_time, past)
        age(session, :end_time, DateTime.add(past, 90, :minute))

        {:ok, view, _html} = open(profile)

        wait_until(fn -> has_element?(view, "[data-testid='sessions-none']") end)
        assert render(view) =~ "This event has ended."
        refute has_element?(view, @date)
      end
    end
  end

  defp step(view), do: Page.assigns(view).current_state

  # A 90-minute session three days out, picked, with the details form open.
  defp open_form(profile, meeting_type) do
    {:ok, session} =
      PlannedSessions.add(meeting_type, meeting_type.user_id, in_days(3, ~T[18:00:00]))

    {:ok, view, _html} = open(profile)
    wait_until(fn -> has_element?(view, @entry) end)
    view |> element(@entry) |> render_click()
    BookingDriver.pick_time(view, "6:00 PM")
    unless has_element?(view, "form[data-fact='attendee']"), do: BookingDriver.continue(view)

    {view, session}
  end

  defp assert_sent_back(view, new_end) do
    wait_until(fn -> render(view) =~ "The host has changed how long this meeting lasts." end)
    wait_until(fn -> has_element?(view, @entry, new_end) end)
    assert Page.assigns(view).selected_time == nil
  end

  defp live_participants(session) do
    Repo.all(
      from(p in ParticipantSchema, where: p.meeting_id == ^session.id and is_nil(p.cancelled_at))
    )
  end

  # Nothing on the page lets the visitor reach a time: the session cannot be
  # chosen, the calendar is not drawn, and no time or booking form is offered.
  defp assert_nothing_to_book(view) do
    refute has_element?(view, "#{@entry}:not([disabled])")
    refute has_element?(view, "#{@entry} [data-testid='seat-badge']")
    refute has_element?(view, @date)
    refute has_element?(view, @time)
    refute has_element?(view, "form[data-fact='attendee']")
  end

  describe "the organiser's page" do
    @tag :capture_log
    test "leaves out a fixed-date type nobody can sign up for", %{user: user} do
      {profile, meeting_type} = setup_page(user, "2")
      insert(:meeting_type, user: user, name: "Solo Call", duration_minutes: 30, is_active: true)

      {:ok, _view, html} = live(build_conn(), "/#{profile.username}?timezone=Etc/UTC")
      refute html =~ "Introduction to X"
      assert html =~ "Solo Call"

      {:ok, _session} =
        PlannedSessions.add(meeting_type, meeting_type.user_id, in_days(3, ~T[18:00:00]))

      {:ok, _view, html} = live(build_conn(), "/#{profile.username}?timezone=Etc/UTC")
      assert html =~ "Introduction to X"
    end

    @tag :capture_log
    test "lists a fixed-date type with the lengths of its dates", %{user: user} do
      {profile, meeting_type} = setup_page(user, "2")
      insert(:meeting_type, user: user, name: "Solo Call", duration_minutes: 45, is_active: true)

      for {days, minutes} <- [{3, 30}, {4, 240}] do
        {:ok, _session} =
          PlannedSessions.add(meeting_type, meeting_type.user_id, in_days(days, ~T[18:00:00]),
            duration_minutes: minutes
          )
      end

      {:ok, _view, html} = live(build_conn(), "/#{profile.username}?timezone=Etc/UTC")
      assert html =~ "30–240 min"
      assert html =~ "45 minutes"
      refute html =~ "1 hour 30 minutes"
    end
  end
end
