defmodule TymeslotWeb.Live.Themes.AbuseReportLinkTest do
  @moduledoc """
  The faint "Report this page" link on every shipped theme, while abuse
  reports are on: it leads to the host's report form, naming the poll on a
  poll's page. A booking page shows it on what the visitor lands on and
  drops it past that, whether that is the overview, a meeting type's own link
  or an address copied partway through a booking, and no page shows it while
  reports are off or for a host the instance's page link policy leaves out.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :themes
  @moduletag :security

  import Mox
  import Tymeslot.BookingTestHelpers, only: [seed_booking_account: 3]
  import Tymeslot.AbuseReportTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.JourneyFixtureHelpers, only: [live_assigns: 1, seed_organiser: 3]

  alias Phoenix.LiveView.Socket
  alias Tymeslot.BookingTestHelpers
  alias Tymeslot.Test.ReportLinkForOneUser
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.Live.Shared.SubmitClock
  alias TymeslotWeb.Themes.Shared.ReportLink
  alias TymeslotWeb.ThemeTestMatrix

  @link "a[data-testid='report-page-link']"

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    TestMocks.setup_email_mocks()
    TestMocks.setup_subscription_mocks()

    Tymeslot.CalendarMock
    |> stub(:get_events_for_range_fresh, fn _user_id, _start, _end -> {:ok, []} end)
    |> stub(:get_booking_integration_info, fn _user_id -> {:error, :no_integration} end)

    enable_abuse_reports()
    :ok
  end

  defp report_href(view) do
    [href] =
      view
      |> render()
      |> Floki.parse_document!()
      |> Floki.find(@link)
      |> Floki.attribute("href")

    URI.parse(href)
  end

  # The address the page gives a visitor who came by the meeting type's own
  # link and reached the details, opened afresh.
  defp open_details(conn, profile) do
    {:ok, view, _html} = live(conn, ~p"/#{profile.username}/quick-chat")
    BookingDriver.book(view, until: :attendee)

    {:ok, view, _html} = live(build_conn(), BookingTestHelpers.last_patched_url(view))
    view
  end

  # The address the page gives a visitor who chose the meeting type on the
  # overview and reached the calendar, opened afresh.
  defp open_calendar_via_overview(conn, profile) do
    {:ok, view, _html} = live(conn, ~p"/#{profile.username}")
    BookingDriver.choose_meeting_type(view, "quick-chat")
    BookingDriver.continue(view)
    refute has_element?(view, @link)

    {:ok, view, _html} = live(build_conn(), BookingTestHelpers.last_patched_url(view))
    view
  end

  # Whether a page landing with `assigns` shows the link, when its socket
  # joined `mounts` times before. `Phoenix.LiveViewTest` joins with `_mounts`
  # 0 every time, so a reconnect is a socket built as LiveView builds one.
  defp landed(assigns, mounts) do
    socket = %Socket{
      transport_pid: self(),
      private: %{connect_params: %{"_mounts" => mounts}},
      assigns: Map.delete(assigns, :report_link_landing)
    }

    {:cont, socket} = SubmitClock.on_mount(:default, %{}, %{}, socket)
    ReportLink.show?(ReportLink.assign_landing(socket).assigns)
  end

  for theme <- ThemeTestMatrix.all() do
    describe "#{theme.slug}" do
      setup do
        seed_booking_account(unquote(theme.id), "report-#{unquote(theme.slug)}", "Etc/UTC")
      end

      test "#{theme.slug} overview links to the host's report form",
           %{conn: conn, profile: profile} do
        {:ok, view, _html} = live(conn, ~p"/#{profile.username}")

        assert %URI{path: path, query: nil} = report_href(view)
        assert path == "/report/#{profile.username}"
        assert has_element?(view, @link, "Report this page")
      end

      test "#{theme.slug} poll page names the poll", %{conn: conn, user: user, profile: profile} do
        poll = insert(:poll, user: user)
        insert(:poll_time_slot, poll: poll)

        {:ok, view, _html} = live(conn, "/#{profile.username}/poll/#{poll.token}")

        assert has_element?(view, "[data-testid='poll-voting']")
        assert %URI{path: path, query: query} = report_href(view)
        assert path == "/report/#{profile.username}"
        assert URI.decode_query(query) == %{"poll" => poll.token}
      end

      test "#{theme.slug} payment cancelled keeps the link", %{
        conn: conn,
        user: user,
        profile: profile
      } do
        meeting = insert(:meeting, organizer_user_id: user.id, status: :awaiting_payment)

        {:ok, view, _html} =
          live(conn, "/themes/#{unquote(theme.slug)}/payment-cancelled/#{meeting.id}")

        assert report_href(view).path == "/report/#{profile.username}"
      end

      test "#{theme.slug} drops the link past the journey's first moment",
           %{conn: conn, profile: profile} do
        {:ok, view, _html} = live(conn, ~p"/#{profile.username}")
        assert has_element?(view, @link)

        BookingDriver.book(view, until: :attendee)

        assert has_element?(view, "form[data-fact='attendee']")
        refute has_element?(view, @link)
      end

      test "#{theme.slug} shows the link on a meeting type's own link until the details",
           %{conn: conn, profile: profile} do
        {:ok, view, html} = live(conn, ~p"/#{profile.username}/quick-chat")

        assert html =~ "report-page-link"
        assert report_href(view).path == "/report/#{profile.username}"

        BookingDriver.book(view, until: :attendee)

        assert has_element?(view, "form[data-fact='attendee']")
        refute has_element?(view, @link)
      end

      test "#{theme.slug} shows the link on an address opening on the details",
           %{conn: conn, profile: profile} do
        view = open_details(conn, profile)

        assert has_element?(view, "form[data-fact='attendee']")
        assert has_element?(view, @link)
      end

      test "#{theme.slug} keeps the link off the details a reconnect lands on",
           %{conn: conn, profile: profile} do
        assigns = conn |> open_details(profile) |> live_assigns()

        assert landed(assigns, 0)
        refute landed(assigns, 1)
      end

      test "#{theme.slug} shows the link on an overview visit's address opened further on",
           %{conn: conn, profile: profile} do
        view = open_calendar_via_overview(conn, profile)

        assert live_assigns(view).entered_via_overview
        assert has_element?(view, "[data-fact='date']")
        assert has_element?(view, @link)

        BookingDriver.book(view, until: :attendee)
        refute has_element?(view, @link)
      end

      test "#{theme.slug} keeps the link off the calendar an overview visit reconnects on",
           %{conn: conn, profile: profile} do
        assigns = conn |> open_calendar_via_overview(profile) |> live_assigns()

        assert landed(assigns, 0)
        refute landed(assigns, 1)
      end

      test "#{theme.slug} offers no link on a host the page link policy leaves out",
           %{conn: conn, user: user, profile: profile} do
        with_scoped_config(:tymeslot, :abuse_report_link_policy, ReportLinkForOneUser)
        with_scoped_config(:tymeslot, :test_report_link_user_id, user.id + 1)

        {:ok, view, _html} = live(conn, ~p"/#{profile.username}")

        assert has_element?(view, "[data-booker-root]")
        refute has_element?(view, @link)
      end

      test "#{theme.slug} offers no link while reports are off", %{conn: conn, profile: profile} do
        with_scoped_config(:tymeslot, :abuse_reports_enabled, false)

        {:ok, view, _html} = live(conn, ~p"/#{profile.username}")

        assert has_element?(view, "[data-booker-root]")
        refute has_element?(view, @link)
      end
    end
  end

  for theme <- ThemeTestMatrix.all() do
    test "#{theme.slug} shows the link on the length a meeting type's own link asks first",
         %{conn: conn} do
      %{profile: profile} =
        seed_organiser(unquote(theme.id), "report-length-#{unquote(theme.slug)}",
          types: [[name: "Quick Chat", duration_minutes: 30, extra_lengths_minutes: [60, 15]]]
        )

      {:ok, view, _html} = live(conn, ~p"/#{profile.username}/quick-chat")

      assert BookingDriver.lengths(view) != []
      assert has_element?(view, @link)

      BookingDriver.book(view, until: :attendee)
      refute has_element?(view, @link)
    end
  end
end
