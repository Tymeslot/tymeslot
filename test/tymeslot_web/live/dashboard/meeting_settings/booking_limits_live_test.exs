defmodule TymeslotWeb.Dashboard.MeetingSettings.BookingLimitsLiveTest do
  @moduledoc """
  The two places a host caps their bookings: across every meeting type on the
  meeting types page, and per meeting type in its editor. Both render the same
  fields; these check each still saves.
  """
  use TymeslotWeb.LiveCase, async: true

  @moduletag :meeting_types
  @moduletag :live

  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.Management
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Profiles

  setup :setup_dashboard_user

  defp change_cap(view, field, value) do
    view
    |> element("#meeting-type-booking-limits-#{field}")
    |> render_change(%{"meeting_type" => %{field => value}})
  end

  defp stored_caps(meeting_type) do
    stored = MeetingTypes.get_meeting_type(meeting_type.id, meeting_type.user_id)
    {stored.max_bookings_per_day, stored.max_bookings_per_week, stored.max_bookings_per_month}
  end

  describe "Booking limits" do
    test "a meeting type's per-day cap is saved as it is typed", %{conn: conn, user: user} do
      meeting_type = insert(:meeting_type, user: user)

      {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")

      view
      |> element("[phx-click='edit_type'][phx-value-id='#{meeting_type.id}']")
      |> render_click()

      view
      |> element("#meeting-type-booking-limits-max_bookings_per_day")
      |> render_change(%{"meeting_type" => %{"max_bookings_per_day" => "4"}})

      assert MeetingTypes.get_meeting_type(meeting_type.id, user.id).max_bookings_per_day == 4

      assert has_element?(
               view,
               ~s|#meeting-type-booking-limits-max_bookings_per_day[value="4"]|
             )
    end

    # Each input sends only its own value.
    test "changing or clearing one of a meeting type's caps keeps the others", %{
      conn: conn,
      user: user
    } do
      meeting_type =
        insert(:meeting_type,
          user: user,
          max_bookings_per_day: 3,
          max_bookings_per_week: 10,
          max_bookings_per_month: 40
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")

      view
      |> element("[phx-click='edit_type'][phx-value-id='#{meeting_type.id}']")
      |> render_click()

      change_cap(view, "max_bookings_per_day", "5")
      assert stored_caps(meeting_type) == {5, 10, 40}

      change_cap(view, "max_bookings_per_week", "")
      assert stored_caps(meeting_type) == {5, nil, 40}
    end

    test "the account-wide weekly cap is saved and confirmed", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")

      assert has_element?(view, "#booking-limits-heading", "Booking Limits")

      view
      |> form("#booking-limits-form")
      |> render_change(%{"_target" => ["max_bookings_per_week"], "max_bookings_per_week" => "12"})

      assert Profiles.get_profile(user.id).max_bookings_per_week == 12
      assert render(view) =~ "Booking limit updated to 12 bookings"
    end
  end

  describe "the weekly cap names the host's first day of the week" do
    test "Monday when the host has not chosen one", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")

      assert has_element?(view, "#booking-limits-week-start", "Weeks start on Monday")
    end

    test "Sunday on both limit forms once the host chose it in Calendar Settings",
         %{conn: conn, user: user} do
      {:ok, _prefs} = Management.save_preferences(user.id, %{week_start_day: "sunday"})
      meeting_type = insert(:meeting_type, user: user)

      {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")

      assert has_element?(view, "#booking-limits-week-start", "Weeks start on Sunday")

      view
      |> element("[phx-click='edit_type'][phx-value-id='#{meeting_type.id}']")
      |> render_click()

      assert has_element?(
               view,
               "#meeting-type-booking-limits-week-start",
               "Weeks start on Sunday"
             )
    end
  end
end
