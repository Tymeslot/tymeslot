defmodule TymeslotWeb.Dashboard.UnreadableCalendarJourneyTest do
  @moduledoc """
  The owner's journey through a calendar its server stopped letting Tymeslot
  read: every dashboard page says that the booking page offers no times and
  links to the calendar's card, which says what to do. Setting the calendar
  to show only ends it.
  """

  use TymeslotWeb.LiveCase, async: true

  import Tymeslot.AuthTestHelpers

  @moduletag :integration
  @moduletag :calendar

  alias Ecto.Changeset
  alias Tymeslot.BookingTestHelpers
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.CalDAV.Errors
  alias Tymeslot.Integrations.Calendar.ReadRefusal
  alias Tymeslot.Integrations.Calendar.ReadRefusal.Reads
  alias Tymeslot.Onboarding
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

  @notice "#unreadable-calendar-notice"
  @calendars_tab "/dashboard/integrations?tab=calendars"
  @team "/dav/team/"

  setup %{conn: conn} do
    TestMocks.setup_all_mocks()

    %{user: user} =
      BookingTestHelpers.seed_booking_account("1", "unreadablejourney", "America/New_York")

    {:ok, user} = Onboarding.complete_onboarding(user)
    [%{id: integration_id}] = Calendar.list_integrations(user.id)

    # What a completed sync that was refused the calendar leaves behind.
    integration =
      Calendar.CalendarIntegrationSchema
      |> Repo.get!(integration_id)
      |> Changeset.change(
        provider: "caldav",
        calendar_paths: ["/dav/own/", @team],
        default_booking_calendar_id: "/dav/own/",
        calendar_list: [
          %{id: "/dav/own/", path: "/dav/own/", name: "Own", selected: true},
          %{id: @team, path: @team, name: "Team rota", selected: true, read_only: true}
        ],
        sync_error: Errors.describe_error({:blocking_calendar_refused, "Team rota"})
      )
      |> Repo.update!()

    :ok =
      integration
      |> Repo.reload!()
      |> ReadRefusal.settle(%Reads{refused: [@team], unanswered: []})

    conn = conn |> init_test_session(%{}) |> log_in_user(user)
    %{conn: conn, user: user, integration: integration}
  end

  test "the dashboard says why the page offers no times until the calendar is shown only",
       %{conn: conn, user: user, integration: integration} do
    {:ok, view, html} = live(conn, ~p"/dashboard/overview")

    assert view |> element(@notice) |> render() =~
             "Your booking page offers no times, because the calendar server refuses access to Team rota."

    assert has_element?(view, "#{@notice} a[href='#{@calendars_tab}']")
    assert html =~ "Access to Team rota is refused, so your booking page offers no times"
    refute has_element?(view, "#refused-calendar-notice")

    {:ok, _view, card} = live(conn, @calendars_tab)
    assert card =~ "refused access to the calendar “Team rota”, so your booking page offers no"

    {:ok, _shown} = Calendar.set_calendar_state(user.id, integration.id, @team, :show)

    {:ok, view, html} = live(conn, ~p"/dashboard/overview")
    refute has_element?(view, @notice)
    refute html =~ "Access to Team rota is refused"
  end
end
