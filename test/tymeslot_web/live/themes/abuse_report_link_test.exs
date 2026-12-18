defmodule TymeslotWeb.Live.Themes.AbuseReportLinkTest do
  @moduledoc """
  The faint "Report this page" link on every shipped theme, while abuse
  reports are on: it leads to the host's report form, naming the poll on a
  poll's page. A booking page shows it on the journey's first moment only,
  and no page shows it while reports are off or for a host the instance's
  page link policy leaves out.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :themes
  @moduletag :security

  import Mox
  import Tymeslot.BookingTestHelpers, only: [seed_booking_account: 3]
  import Tymeslot.AbuseReportTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Test.ReportLinkForOneUser
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver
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
end
