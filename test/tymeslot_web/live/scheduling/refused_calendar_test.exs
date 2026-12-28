defmodule TymeslotWeb.Live.Scheduling.RefusedCalendarTest do
  @moduledoc """
  A booking page whose organiser's calendar refused its credentials offers no
  times until the organiser reconnects it. A guest is told the page cannot
  show times, with no promise that retrying helps and no word of which
  calendar failed; the organiser, signed in or holding a preview token, is
  told which calendar it is and where to reconnect it. The same goes for a
  calendar its server will not let be read, which the organiser settles in the
  calendar settings. A calendar that is
  merely unreachable still tells the guest to try again shortly.
  """

  use TymeslotWeb.LiveCase, async: true

  import Mox
  import Tymeslot.Factory

  @moduletag :scheduling
  @moduletag :calendar
  @moduletag :live

  alias Ecto.Changeset
  alias Tymeslot.AuthTestHelpers
  alias Tymeslot.BookingTestHelpers
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.HealthCheck.AvailabilityRefusalSchema
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.BookingDriver.Page
  alias TymeslotWeb.Live.Scheduling.PreviewToken
  alias TymeslotWeb.ThemeTestMatrix

  @calendar_name "Work iCloud"
  @unreadable_name "Team rota"
  @notice "[data-testid='calendar-refused-notice']"
  @transient "Please try again in a few minutes."
  @slow "Calendar is loading slowly"
  @retry "[data-testid='retry-availability']"
  @disconnected "This booking page can&#39;t show times right now."

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    TestMocks.setup_all_mocks()

    # Every read of the organiser's calendars fails, as a refused credential
    # makes it fail.
    stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end ->
      {:error, :all_calendars_unavailable}
    end)

    :ok
  end

  # The month is read before a day can be picked, so its notice is the first a
  # guest sees. Every registered theme, so the shared blocks are covered too.
  for theme <- ThemeTestMatrix.registered() do
    describe "the calendar before a day is opened, on #{theme.name}" do
      setup do
        BookingTestHelpers.seed_booking_account(
          unquote(theme.id),
          "refusedmonth#{unquote(theme.id)}",
          "America/New_York"
        )
      end

      @tag :capture_log
      test "says the page cannot show times, with no retry, when the calendar is refused",
           %{conn: conn, profile: profile} do
        flag_refused()
        view = open_calendar(conn, profile)

        html = render(view)
        assert html =~ @disconnected
        refute html =~ @slow
        refute has_element?(view, @retry)
      end

      @tag :capture_log
      test "offers a retry when the calendar is merely unreachable",
           %{conn: conn, profile: profile} do
        view = open_calendar(conn, profile)

        html = render(view)
        assert html =~ @transient
        refute html =~ @slow
        refute html =~ @disconnected
        assert has_element?(view, @retry)
      end
    end
  end

  for theme <- ThemeTestMatrix.all() do
    describe "#{theme.name}" do
      setup do
        account =
          BookingTestHelpers.seed_booking_account(
            unquote(theme.id),
            "refused#{unquote(theme.id)}",
            "America/New_York"
          )

        Repo.update_all(CalendarIntegrationSchema, set: [name: @calendar_name])
        account
      end

      @tag :capture_log
      test "a guest is told the page cannot show times, not to retry, when the calendar is refused",
           %{conn: conn, profile: profile} do
        flag_refused()
        html = open_day(conn, profile)

        assert html =~ @disconnected
        refute html =~ @transient
        refute html =~ @calendar_name
        refute has_element?(open_view(conn, profile), @notice)
      end

      @tag :capture_log
      test "a guest is told to try again when the calendar is merely unreachable",
           %{conn: conn, profile: profile} do
        html = open_day(conn, profile)

        assert html =~ @transient
        refute html =~ @disconnected
      end

      @tag :capture_log
      test "the signed-in organiser is told which calendar to reconnect, on arrival",
           %{conn: conn, profile: profile, user: user} do
        flag_refused()
        view = open_view(sign_in(conn, user), profile)

        assert view |> element(@notice) |> render() =~ @calendar_name

        assert has_element?(
                 view,
                 "#{@notice} a[href='/dashboard/integrations?tab=calendars']"
               )
      end

      @tag :capture_log
      test "a calendar its server will not let be read is named to the organiser alone",
           %{conn: conn, profile: profile, user: user} do
        refuse_reading()

        guest_page = open_day(conn, profile)
        assert guest_page =~ @disconnected
        refute guest_page =~ @unreadable_name

        notice = conn |> sign_in(user) |> open_view(profile) |> element(@notice) |> render()
        assert notice =~ "the calendar server refuses access to #{@unreadable_name}."
        refute notice =~ "Reconnect"
        assert notice =~ "/dashboard/integrations?tab=calendars"
      end

      @tag :capture_log
      test "the organiser previewing with a token is told too",
           %{conn: conn, profile: profile, user: user} do
        flag_refused()

        {:ok, view, _html} =
          live(
            conn,
            "/#{profile.username}?preview=true&preview_token=#{PreviewToken.sign(user.id)}"
          )

        assert view |> element(@notice) |> render() =~ @calendar_name
      end

      @tag :capture_log
      test "another signed-in user sees no notice",
           %{conn: conn, profile: profile} do
        flag_refused()
        view = open_view(sign_in(conn, insert(:user)), profile)

        refute has_element?(view, @notice)
      end

      @tag :capture_log
      test "the organiser sees no notice while every calendar is connected",
           %{conn: conn, profile: profile, user: user} do
        view = open_view(sign_in(conn, user), profile)

        refute has_element?(view, @notice)
      end
    end
  end

  @tag :capture_log
  test "the organiser's notice keeps the usual form of address on a page informal to guests", %{
    conn: conn
  } do
    %{profile: profile, user: user} =
      BookingTestHelpers.seed_booking_account("1", "refusedinformal", "America/New_York")

    profile |> Changeset.change(guest_address_form: "informal") |> Repo.update!()
    flag_refused()

    {:ok, view, _html} = conn |> sign_in(user) |> live("/#{profile.username}?locale=de")
    assert render(view) =~ "Wähle eine Option"

    notice = view |> element(@notice) |> render()
    assert notice =~ "Ihr Kalender"
    refute notice =~ "Dein"
  end

  # A calendar that cannot be read refuses the organiser's own look at the
  # page as it refuses a guest's, but turned nobody away: only the guest's is
  # counted towards the unreadable-calendar alert.
  describe "the refusals counted for the alert" do
    setup do
      BookingTestHelpers.seed_booking_account(
        hd(ThemeTestMatrix.ids()),
        "refusedcount",
        "America/New_York"
      )
    end

    @tag :capture_log
    test "a guest's visit is counted", %{conn: conn, profile: profile} do
      open_day(conn, profile)

      assert [%{user_id: user_id}] = Repo.all(AvailabilityRefusalSchema)
      assert user_id == profile.user_id
    end

    @tag :capture_log
    test "the organiser's preview is not", %{conn: conn, profile: profile, user: user} do
      open_day(conn, profile, "&preview=true&preview_token=#{PreviewToken.sign(user.id)}")

      assert Repo.all(AvailabilityRefusalSchema) == []
    end

    @tag :capture_log
    test "the signed-in organiser's visit is not", %{conn: conn, profile: profile, user: user} do
      open_day(sign_in(conn, user), profile)

      assert Repo.all(AvailabilityRefusalSchema) == []
    end
  end

  defp sign_in(conn, user) do
    conn |> init_test_session(%{}) |> AuthTestHelpers.log_in_user(user)
  end

  defp flag_refused, do: Repo.update_all(CalendarIntegrationSchema, set: [needs_reauth: true])

  defp refuse_reading do
    for integration <- Repo.all(CalendarIntegrationSchema) do
      integration
      |> Changeset.change(
        reads_refused_calendar_id: "/team/",
        calendar_list: [%{id: "/team/", name: @unreadable_name, selected: true}]
      )
      |> Repo.update!()
    end
  end

  defp open_view(conn, profile, query \\ "") do
    {:ok, view, _html} = live(conn, "/#{profile.username}?timezone=#{profile.timezone}#{query}")
    view
  end

  # Opens the page and takes the way to the schedule, where the month's fetch
  # (and a week view's week) has failed.
  defp open_calendar(conn, profile, query \\ "") do
    view = open_view(conn, profile, query)

    # A page that defaults an only type offers no choice of it.
    type = List.first(BookingDriver.meeting_types(view)) || Page.assigns(view).selected_duration
    BookingDriver.choose_meeting_type(view, type)
    BookingDriver.continue(view)
    BookingDriver.load(view)
    assert Page.assigns(view).availability_status == :error
    view
  end

  # Picks tomorrow on the calendar, then returns the page once the day's fetch
  # has failed.
  defp open_day(conn, profile, query \\ "") do
    view = open_calendar(conn, profile, query)

    tomorrow =
      profile.timezone
      |> DateTime.now!()
      |> DateTime.to_date()
      |> Date.add(1)
      |> Date.to_iso8601()

    BookingDriver.pick_date(view, tomorrow)
    wait_until(fn -> :sys.get_state(view.pid).socket.assigns[:calendar_error] != nil end)
    render(view)
  end
end
