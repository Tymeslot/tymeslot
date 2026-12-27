defmodule TymeslotWeb.Scheduling.PackageBookingPageTest do
  @moduledoc """
  A package on its public booking page: its dates in place of a calendar, a
  booking of all of them at once, a package that cannot be booked, and dates
  that change while the page is open.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :integration
  @moduletag :scheduling
  @moduletag :live

  import Ecto.Query, only: [from: 2]
  import Mox
  import Tymeslot.BookingTestHelpers, only: [run_calendar_refresh: 1]
  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]
  import Tymeslot.Factory
  import Tymeslot.JourneyFixtureHelpers, only: [live_assigns: 1]
  import Tymeslot.PackageTestHelpers

  alias Tymeslot.BookingSeries.SeriesSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.Meetings.SeatBroadcast
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Profiles
  alias Tymeslot.Repo
  alias Tymeslot.Security.SubmitTiming
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.ThemeTestMatrix

  @date "[data-testid='package-date']"
  @closed "[data-testid='package-closed']"
  @form "form[data-fact='attendee']"
  @attendee %{name: "Ada Guest", email: "ada@example.com", message: ""}
  @nbsp <<0xA0::utf8>>
  @question %{
    "id" => "cf-goal",
    "type" => "short_text",
    "label" => "What would you like to make?",
    "required" => true,
    "position" => 0
  }

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    TestMocks.setup_all_mocks()

    %{user: insert(:user)}
  end

  defp setup_package(user, theme, type_attrs \\ []) do
    profile =
      insert(:profile,
        user: user,
        username: "package-#{theme}-#{System.unique_integer([:positive])}",
        booking_theme: theme,
        timezone: "Etc/UTC"
      )

    insert(:calendar_integration, user: user, is_active: true)
    type = package_type(%{user: user}, type_attrs)

    dates = [
      plan!(type, at(5)),
      plan!(type, at(12), duration_minutes: 90),
      plan!(type, at(19))
    ]

    %{profile: profile, type: type, dates: dates}
  end

  defp open(profile, query \\ "timezone=Etc/UTC", conn \\ build_conn()) do
    {:ok, view, _html} = live(conn, "/#{profile.username}/pottery-course?#{query}")
    wait_until(fn -> has_element?(view, "[data-testid='package']") end)
    view
  end

  # On to the details: a step's Next, or nothing on a page that shows them
  # below the dates.
  defp to_details(view) do
    unless has_element?(view, @form), do: BookingDriver.continue(view)
    assert has_element?(view, @form)
  end

  # Every place on `date` taken by other bookers.
  defp fill(date) do
    insert_list(date.capacity, :participant, meeting: Repo.get!(MeetingSchema, date.id))
  end

  # One of the `seats` a full date held, given back, as open pages hear of it.
  defp give_back([seat | _rest], type) do
    Repo.delete!(seat)
    SeatBroadcast.broadcast_seat_change(type.id)
  end

  # A booking link's name and email, which only the browser's connection carries.
  defp prefilled_conn do
    put_connect_params(build_conn(), %{
      "attendee_prefill" => %{"name" => "Ada Guest", "email" => "ada@example.com"}
    })
  end

  defp assert_prefilled(view) do
    assert has_element?(view, "#{@form} input[name='booking[name]'][value='Ada Guest']")
    assert has_element?(view, "#{@form} input[name='booking[email]'][value='ada@example.com']")
  end

  # What a page that heard nothing of the change still shows.
  defp move_silently(date, starts_at) do
    Repo.update_all(from(m in MeetingSchema, where: m.id == ^date.id),
      set: [start_time: starts_at, end_time: DateTime.add(starts_at, 3600)]
    )
  end

  defp shown_dates(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.find("#{@date} .series-list__when")
    |> Enum.map(&(&1 |> Floki.text() |> String.trim()))
  end

  defp clock(shown), do: shown |> String.split(", ", parts: 2) |> List.last()

  defp seats(user) do
    Repo.all(
      from(p in ParticipantSchema,
        join: m in assoc(p, :meeting),
        where: m.organizer_user_id == ^user.id and p.email == "ada@example.com",
        order_by: m.start_time,
        select: m.start_time
      )
    )
  end

  defp answers(user) do
    Repo.all(
      from(p in ParticipantSchema,
        join: m in assoc(p, :meeting),
        where: m.organizer_user_id == ^user.id and p.email == "ada@example.com",
        select: p.custom_field_answers
      )
    )
  end

  for %{id: theme, name: name} <- ThemeTestMatrix.registered() do
    describe "#{name}, booking" do
      @tag :capture_log
      test "shows every date and books them all together", %{user: user} do
        %{profile: profile, type: type} = setup_package(user, unquote(theme))
        view = open(profile)

        assert Enum.map(shown_dates(view), &clock/1) == [
                 "10:00 AM#{@nbsp}– 11:00 AM",
                 "10:00 AM#{@nbsp}– 11:30 AM",
                 "10:00 AM#{@nbsp}– 11:00 AM"
               ]

        BookingDriver.book(view, attendee: @attendee)

        assert seats(user) == [at(5), at(12), at(19)]

        assert [%{mode: :package}] =
                 Repo.all(from(s in SeriesSchema, where: s.meeting_type_id == ^type.id))
      end

      @tag :capture_log
      test "asks the package's question once, for every date", %{user: user} do
        %{profile: profile, type: type} = setup_package(user, unquote(theme))
        {:ok, _type} = MeetingTypes.update_meeting_type(type, %{"custom_fields" => [@question]})

        # A journey may ask the question before it shows the dates.
        {:ok, view, _html} =
          live(build_conn(), "/#{profile.username}/pottery-course?timezone=Etc/UTC")

        BookingDriver.book(view, attendee: @attendee, answers: %{@question["id"] => "A teapot"})

        assert seats(user) == [at(5), at(12), at(19)]
        assert answers(user) == List.duplicate(%{@question["id"] => "A teapot"}, 3)
      end

      @tag :capture_log
      test "is chosen on the organiser's page and booked to the end", %{user: user} do
        %{profile: profile} = setup_package(user, unquote(theme))

        insert(:meeting_type,
          user: user,
          name: "Solo Call",
          duration_minutes: 30,
          is_active: true
        )

        {:ok, view, _html} = live(build_conn(), "/#{profile.username}?timezone=Etc/UTC")

        BookingDriver.book(view, meeting_type: "pottery-course", attendee: @attendee)

        assert seats(user) == [at(5), at(12), at(19)]
      end

      @tag :capture_log
      test "is booked to the end inside another site's page", %{user: user} do
        %{profile: profile} = setup_package(user, unquote(theme))
        {:ok, _profile} = Profiles.update_allowed_embed_domains(profile, ["example.com"])
        conn = put_req_header(build_conn(), "referer", "https://example.com/page")

        {:ok, view, _html} =
          live(conn, "/#{profile.username}/pottery-course?timezone=Etc/UTC&embed=1")

        assert live_assigns(view).embedded
        BookingDriver.book(view, attendee: @attendee)

        assert seats(user) == [at(5), at(12), at(19)]
      end
    end
  end

  for %{id: theme, name: name} <- ThemeTestMatrix.all() do
    describe name do
      @tag :capture_log
      test "shows the dates instead of a calendar", %{user: user} do
        %{profile: profile} = setup_package(user, unquote(theme), last_spots_threshold: 5)
        view = open(profile)

        assert has_element?(view, "[data-testid='package-title']", "3 dates, booked together")

        assert has_element?(
                 view,
                 "[data-testid='package'] [data-testid='seat-badge']",
                 "3 spots left"
               )

        refute has_element?(view, @closed)
        refute has_element?(view, "[data-testid='session-entry']")
        refute has_element?(view, "[data-fact='date'], [data-fact='time'], [data-fact='slot']")
        refute has_element?(view, "[data-intent='earlier'], [data-intent='later']")
        # Its dates have lengths of their own, so the type's names none of them.
        refute has_element?(view, "[data-moment]", "60 min")
        assert has_element?(view, "[data-moment]", "3 dates")
      end

      @tag :capture_log
      test "names the package on the form and the confirmation", %{user: user} do
        %{profile: profile} = setup_package(user, unquote(theme))
        view = open(profile)
        to_details(view)

        assert has_element?(view, "[data-testid='booking-series-summary']", "3 dates, first on")
        assert has_element?(view, "[data-intent='submit']", "Book all 3 dates")
        refute has_element?(view, "[data-testid='booking-next-day-end']")

        BookingDriver.submit(view, @attendee)
        page = BookingDriver.await_confirmation(view)

        assert page =~ "Your package of 3 dates is booked"

        assert has_element?(
                 view,
                 "[data-testid='series-booked-session']:nth-child(2)",
                 "10:00 AM#{@nbsp}– 11:30 AM"
               )

        assert has_element?(view, "[data-testid='series-manage']", "Manage your package")
        refute page =~ "60 min"
        refute page =~ "3 sessions"
      end

      @tag :capture_log
      test "shows the dates in the booker's timezone, whichever they choose", %{user: user} do
        %{profile: profile} = setup_package(user, unquote(theme))
        view = open(profile, "timezone=Asia/Tokyo")
        assert view |> shown_dates() |> hd() |> clock() == "07:00 PM#{@nbsp}– 08:00 PM"

        change_timezone(view, "Asia/Kolkata")

        assert view |> shown_dates() |> hd() |> clock() == "03:30 PM#{@nbsp}– 04:30 PM"
        BookingDriver.book(view, attendee: @attendee)
        assert seats(user) == [at(5), at(12), at(19)]
      end

      @tag :capture_log
      test "a package with a full date cannot be booked", %{user: user} do
        %{profile: profile, dates: [_first, second, _third]} = setup_package(user, unquote(theme))
        fill(second)
        view = open(profile)

        assert has_element?(view, @closed, "This package is fully booked.")
        assert has_element?(view, "#{@date}[data-status='full']", "Fully booked")
        assert length(shown_dates(view)) == 3
        assert_cannot_continue(view)
      end

      @tag :capture_log
      test "a package whose registration has closed cannot be booked", %{user: user} do
        %{profile: profile, dates: [first | _rest]} = setup_package(user, unquote(theme))

        {:ok, _closed} =
          PlannedSessions.set_registration_close(
            first,
            user.id,
            DateTime.add(DateTime.utc_now(), -60)
          )

        view = open(profile)

        assert has_element?(view, @closed, "Registration for this package is closed.")
        assert has_element?(view, "#{@date}[data-status='closed']", "Registration closed")
        assert_cannot_continue(view)
      end

      @tag :capture_log
      test "an address naming a date that is not the package's opens on its own dates", %{
        user: user
      } do
        %{profile: profile} = setup_package(user, unquote(theme))
        stale = at(8) |> DateTime.to_date() |> Date.to_iso8601()
        view = open(profile, URI.encode("timezone=Etc/UTC&date=#{stale}&time=9:00 AM"))

        BookingDriver.book(view, attendee: @attendee)
        assert seats(user) == [at(5), at(12), at(19)]
      end

      @tag :capture_log
      test "a date the host moves is shown on an open page", %{user: user} do
        %{profile: profile, dates: [_first, _second, third]} = setup_package(user, unquote(theme))
        view = open(profile)

        {:ok, _moved} = PlannedSessions.move(third, user.id, DateTime.add(at(20), 3600), nil)

        wait_until(fn ->
          view |> shown_dates() |> List.last() |> clock() == "11:00 AM#{@nbsp}– 12:00 PM"
        end)

        BookingDriver.book(view, attendee: @attendee)
        assert seats(user) == [at(5), at(12), DateTime.add(at(20), 3600)]
      end

      @tag :capture_log
      test "a calendar sync reads the dates again", %{user: user} do
        %{profile: profile, dates: [_first, _second, third]} = setup_package(user, unquote(theme))
        view = open(profile)
        before = shown_dates(view)
        move_silently(third, DateTime.add(third.start_time, 2, :hour))

        send(view.pid, {:calendar_sync_complete, user.id, 1})
        run_calendar_refresh(view)

        assert Enum.take(shown_dates(view), 2) == Enum.take(before, 2)
        assert List.last(shown_dates(view)) != List.last(before)
      end

      test "a date another booker fills brings the booker back to the dates", %{user: user} do
        %{profile: profile, type: type} = setup_package(user, unquote(theme), max_participants: 2)
        for date <- PlannedSessions.list(type), do: insert(:participant, meeting: date)
        view = open(profile)
        to_details(view)

        {:ok, _booked} =
          book_package(type, [at(5), at(12), at(19)], %{"email" => "grace@example.com"})

        wait_until(fn -> has_element?(view, @closed, "This package is fully booked.") end)
        assert_cannot_continue(view)
      end

      @tag :capture_log
      test "a full package that a place is given back on opens its details as if just reached",
           %{user: user} do
        with_scoped_config(:tymeslot, SubmitTiming, min_ms: 60_000)

        %{profile: profile, type: type, dates: [_first, second, _third]} =
          setup_package(user, unquote(theme))

        seats = fill(second)
        view = open(profile, "timezone=Etc/UTC", prefilled_conn())
        assert_cannot_continue(view)

        give_back(seats, type)
        wait_until(fn -> not has_element?(view, @closed) end)
        to_details(view)

        assert_prefilled(view)
        # The form's clock started with it, so a submission sent at once is timed.
        assert BookingDriver.submit(view) =~ SubmitTiming.message()
        assert seats(user) == []
      end

      @tag :capture_log
      test "a full package that reopens with another date opens its details too", %{user: user} do
        %{profile: profile, type: type, dates: [_first, second, third]} =
          setup_package(user, unquote(theme))

        seats = fill(second)
        view = open(profile, "timezone=Etc/UTC", prefilled_conn())

        move_silently(third, DateTime.add(at(20), 3600))
        give_back(seats, type)
        wait_until(fn -> not has_element?(view, @closed) end)
        to_details(view)

        assert_prefilled(view)
        BookingDriver.submit(view)
        BookingDriver.await_confirmation(view)
        assert seats(user) == [at(5), at(12), DateTime.add(at(20), 3600)]
      end

      @tag :capture_log
      test "a submission of dates that have changed shows the dates as they are", %{user: user} do
        %{profile: profile, dates: [_first, _second, third]} = setup_package(user, unquote(theme))
        view = open(profile)
        to_details(view)
        move_silently(third, DateTime.add(at(20), 3600))

        BookingDriver.submit(view, @attendee)

        wait_until(fn -> has_element?(view, @date) end)
        assert view |> shown_dates() |> List.last() |> clock() == "11:00 AM#{@nbsp}– 12:00 PM"

        assert render(view) =~
                 "The dates of this package have changed. Please check them before you book."

        # The keyboard focus is brought back to the dates with the booker.
        assert has_element?(view, "[data-testid='package'][phx-mounted*='focus']")

        assert seats(user) == []

        # The page came back to the dates itself, so the driver's own
        # `continue/1` would take that for the move it is asked to make.
        if has_element?(view, "[data-intent='continue']"),
          do: view |> element("[data-intent='continue']") |> render_click()

        BookingDriver.submit(view, @attendee)
        BookingDriver.await_confirmation(view)
        assert seats(user) == [at(5), at(12), DateTime.add(at(20), 3600)]
      end

      @tag :capture_log
      test "a date given another length on an open form says the package changed", %{user: user} do
        %{profile: profile, dates: [_first, second, _third]} =
          setup_package(user, unquote(theme))

        view = open(profile)
        to_details(view)

        {:ok, _longer} =
          PlannedSessions.move(second, user.id, second.start_time, nil, duration_minutes: 120)

        wait_until(fn ->
          render(view) =~
            "The dates of this package have changed. Please check them before you book."
        end)

        assert view |> shown_dates() |> Enum.at(1) |> clock() == "10:00 AM#{@nbsp}– 12:00 PM"
      end

      @tag :capture_log
      test "a submission that lost a date shows it as full", %{user: user} do
        %{profile: profile, dates: [_first, second, _third]} = setup_package(user, unquote(theme))
        view = open(profile)
        to_details(view)
        fill(second)

        BookingDriver.submit(view, @attendee)

        wait_until(fn -> has_element?(view, "#{@date}[data-status='full']") end)
        page = render(view)
        assert page =~ "This package can no longer be booked"
        refute page =~ "Pick another time"
        refute page =~ "fewer sessions"
        assert seats(user) == []
        assert_cannot_continue(view)
      end
    end
  end

  describe "the organiser's page" do
    @tag :capture_log
    test "lists a package with its number of dates, until it cannot be booked", %{user: user} do
      %{profile: profile, dates: [first | _rest]} = setup_package(user, "1")
      insert(:meeting_type, user: user, name: "Solo Call", duration_minutes: 30, is_active: true)

      for %{id: theme} <- ThemeTestMatrix.all() do
        {:ok, view, _html} =
          live(build_conn(), "/#{profile.username}?timezone=Etc/UTC&theme=#{theme}")

        card = "[data-fact='meeting_type'][data-value='pottery-course']"
        assert has_element?(view, card, "3 dates")
        refute has_element?(view, card, "60 min")
      end

      fill(first)
      {:ok, _view, html} = live(build_conn(), "/#{profile.username}?timezone=Etc/UTC")
      refute html =~ "Pottery course"
      assert html =~ "Solo Call"
    end
  end

  describe "choosing between a package and another type" do
    # Folio keeps its meeting types on the page, so the choice can change
    # with everything below it open.
    @tag :capture_log
    test "the page reads out the dates, then leaves them with the package", %{user: user} do
      %{profile: profile} = setup_package(user, "4")
      insert(:meeting_type, user: user, name: "Solo Call", duration_minutes: 30, is_active: true)
      {:ok, view, _html} = live(build_conn(), "/#{profile.username}?timezone=Etc/UTC")

      choose(view, "pottery-course")

      assert has_element?(view, "[data-testid='package']")
      assert has_element?(view, @form)
      assert has_element?(view, "#when-step h2[phx-mounted]", "Check the dates")
      refute has_element?(view, "#you-step h2[phx-mounted]")
      # The first date alone would read as the package's only one.
      assert has_element?(view, "[data-testid='summary-bar']", "3 dates")
      refute has_element?(view, "[data-testid='summary-bar-slot']")

      left = choose(view, "solo-call")

      # The package's date was never a time picked for the other type.
      refute left =~ ~s(data-fact="attendee")
      refute has_element?(view, "[data-testid='package']")
      refute has_element?(view, @form)
      refute has_element?(view, "[data-testid='summary-bar-slot']")
      assert has_element?(view, "[data-fact='date']")
    end
  end

  for id <- ["1", "2"] do
    @tag :capture_log
    test "theme #{id}: going back for another type leaves the package's date behind", %{
      user: user
    } do
      %{profile: profile} = setup_package(user, unquote(id))
      insert(:meeting_type, user: user, name: "Solo Call", duration_minutes: 30, is_active: true)
      {:ok, view, _html} = live(build_conn(), "/#{profile.username}?timezone=Etc/UTC")

      BookingDriver.choose_meeting_type(view, "pottery-course")
      wait_until(fn -> has_element?(view, "[data-testid='package']") end)
      view |> element("[data-intent='back']") |> render_click()
      BookingDriver.choose_meeting_type(view, "solo-call")

      wait_until(fn -> has_element?(view, "[data-fact='date']") end)
      refute has_element?(view, "[data-intent='continue']:not([disabled])")
    end
  end

  defp choose(view, slug) do
    view |> element("[data-fact='meeting_type'][data-value='#{slug}']") |> render_click()
    # The choice reaches the page as a message from its moment.
    render(view)
  end

  defp change_timezone(view, timezone) do
    [step | _rest] =
      view
      |> element("[data-moment]:has([data-testid='package'])")
      |> render()
      |> Floki.parse_fragment!()
      |> Floki.attribute("data-moment")

    send(view.pid, {:step_event, String.to_existing_atom(step), :change_timezone, timezone})
    render(view)
  end

  # Neither a way on nor a form: the dates and why they cannot be booked.
  defp assert_cannot_continue(view) do
    refute has_element?(view, @form)
    refute has_element?(view, "[data-intent='continue']:not([disabled])")
  end
end
