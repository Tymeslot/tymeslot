defmodule TymeslotWeb.Dashboard.CalendarSettings.BookingCalendarTest do
  @moduledoc """
  Where bookings go, as the "Manage calendars" modal shows it: the default
  booking calendar told apart from one a meeting type names, how many
  meeting types book into each, the way to the meeting types where each
  one's calendar is chosen, and "Use for bookings", which makes another
  calendar the default.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :live
  @moduletag :calendar

  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.WriteRefusal
  alias Tymeslot.Repo

  setup :setup_dashboard_user

  defp open_manage_modal(conn, integration) do
    {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

    view
    |> element("button[phx-click='manage_calendars'][phx-value-id='#{integration.id}']")
    |> render_click()

    view
  end

  defp row(index), do: "#calendar-selection-calendar-#{index}"
  defp use_for_bookings(index), do: "#calendar-selection-calendar-#{index}-use-for-bookings"

  defp google(user, attrs \\ []) do
    insert(
      :calendar_integration,
      Keyword.merge(
        [
          user: user,
          provider: "google",
          default_booking_calendar_id: "work",
          calendar_list: [
            %{id: "work", name: "Work", primary: true, selected: true},
            %{id: "team", name: "Team", selected: true, blocks_availability: false},
            %{id: "unused", name: "Unused", selected: false},
            %{id: "holidays", name: "Holidays", selected: true, read_only: true}
          ]
        ],
        attrs
      )
    )
  end

  describe "the default booking calendar" do
    test "says meeting types naming no calendar book into it, and how many", %{
      conn: conn,
      user: user
    } do
      integration = google(user)
      insert_list(2, :meeting_type, user: user)
      insert(:meeting_type, user: user, is_archived: true)

      view = open_manage_modal(conn, integration)

      assert has_element?(view, row(0), "Default for bookings")
      refute has_element?(view, row(0), "Booking calendar")

      assert has_element?(
               view,
               "#calendar-selection-calendar-0-booking",
               "Meeting types that name no calendar book into this one."
             )

      assert has_element?(
               view,
               "#calendar-selection-calendar-0-booking",
               "2 meeting types book into this calendar."
             )

      assert has_element?(
               view,
               "#calendar-selection-calendar-0-booking a[href='/dashboard/meeting-settings']",
               "Choose a calendar per meeting type"
             )
    end

    test "is told apart from a calendar only a meeting type names", %{conn: conn, user: user} do
      integration =
        google(user,
          calendar_list: [
            %{id: "work", name: "Work", primary: true, selected: true},
            %{id: "team", name: "Team", selected: true}
          ]
        )

      insert(:meeting_type,
        user: user,
        calendar_integration_id: integration.id,
        target_calendar_id: "team"
      )

      view = open_manage_modal(conn, integration)

      assert has_element?(view, row(1), "Booking calendar")
      refute has_element?(view, row(1), "Default for bookings")
      refute has_element?(view, "#calendar-selection-calendar-1-booking", "name no calendar")

      assert has_element?(
               view,
               "#calendar-selection-calendar-1-booking",
               "1 meeting type books into this calendar."
             )

      assert has_element?(view, "#calendar-selection-calendar-1-booking", "always blocks")
      refute has_element?(view, "#calendar-selection-calendar-0-booking", "meeting type books")
    end
  end

  describe "Use for bookings" do
    test "is offered on the calendars in use that bookings can be written to", %{
      conn: conn,
      user: user
    } do
      view = open_manage_modal(conn, google(user))

      refute has_element?(view, use_for_bookings(0))
      assert has_element?(view, use_for_bookings(1), "Use for bookings")
      refute has_element?(view, use_for_bookings(2))
      refute has_element?(view, use_for_bookings(3))

      assert has_element?(
               view,
               "#calendar-selection-default-booking",
               "makes another calendar the default for their future bookings"
             )
    end

    test "makes the calendar the default for bookings", %{conn: conn, user: user} do
      integration = google(user)
      insert(:meeting_type, user: user)

      view = open_manage_modal(conn, integration)
      view |> element(use_for_bookings(1)) |> render_click()

      assert Repo.reload!(integration).default_booking_calendar_id == "team"

      assert has_element?(
               view,
               "[role='alert']",
               "Meeting types that name no calendar now book into this one."
             )

      assert has_element?(view, row(1), "Default for bookings")
      assert has_element?(view, "#calendar-selection-calendar-1-booking", "1 meeting type")
      refute has_element?(view, use_for_bookings(1))

      # The calendar it replaces keeps blocking, and can now be chosen again.
      refute has_element?(view, row(0), "Default for bookings")
      assert has_element?(view, use_for_bookings(0))
    end

    test "refuses a calendar that cannot take bookings, whatever the browser sends", %{
      conn: conn,
      user: user
    } do
      integration = google(user)
      view = open_manage_modal(conn, integration)

      # The enabled button, its pushed calendar swapped for a read-only one as
      # a hand-crafted client would.
      view
      |> element(use_for_bookings(1))
      |> render_click(%{"calendar_id" => "holidays"})

      assert Repo.reload!(integration).default_booking_calendar_id == "work"
      assert has_element?(view, "[role='alert']", "This calendar cannot take bookings.")
    end

    test "puts a connection that refused a booking back into use", %{conn: conn, user: user} do
      integration = google(user)
      {:ok, _flagged, :new_flag} = WriteRefusal.flag(integration)

      view = open_manage_modal(conn, integration)

      refute has_element?(view, use_for_bookings(0))
      assert has_element?(view, "#calendar-selection-default-booking", "Use for bookings makes")

      view |> element(use_for_bookings(1)) |> render_click()

      assert has_element?(view, row(1), "Default for bookings")

      assert %{default_booking_calendar_id: "team", needs_reauth: false} =
               Repo.reload!(integration)
    end

    test "is not offered on a connection that meeting types naming no calendar do not use",
         %{conn: conn, user: user, profile: profile} do
      main = google(user)
      other = google(user)

      profile |> Changeset.change(primary_calendar_integration_id: main.id) |> Repo.update!()

      view = open_manage_modal(conn, other)

      refute has_element?(view, "#calendar-selection-default-booking")
      refute has_element?(view, row(0), "Default for bookings")
      assert has_element?(view, row(0), "Booking calendar")
      refute has_element?(view, use_for_bookings(1))
    end
  end
end
