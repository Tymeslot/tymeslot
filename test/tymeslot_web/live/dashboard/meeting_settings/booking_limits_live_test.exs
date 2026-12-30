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

  defp open_editor(conn, meeting_type) do
    {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")

    view
    |> element("[phx-click='edit_type'][phx-value-id='#{meeting_type.id}']")
    |> render_click()

    view
  end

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

    for {typed, message} <- [
          {"2.5", "must be a whole number"},
          {"0", "must be greater than or equal to 1"},
          {"-3", "must be greater than or equal to 1"},
          {"501", "must be less than or equal to 500"}
        ] do
      test "a meeting type's cap typed as #{typed} is refused and the stored one kept", %{
        conn: conn,
        user: user
      } do
        meeting_type = insert(:meeting_type, user: user, max_bookings_per_day: 3)
        view = open_editor(conn, meeting_type)
        id = "meeting-type-booking-limits-max_bookings_per_day"

        change_cap(view, "max_bookings_per_day", unquote(typed))

        assert stored_caps(meeting_type) == {3, nil, nil}
        assert has_element?(view, ~s|##{id}[value="#{unquote(typed)}"][aria-invalid="true"]|)
        assert has_element?(view, "##{id}-error", unquote(message))
        assert render(view) =~ "Unsaved changes"
        refute render(view) =~ "All changes saved"
      end
    end

    test "a refused cap does not hold up the others, and is saved once corrected", %{
      conn: conn,
      user: user
    } do
      meeting_type = insert(:meeting_type, user: user, max_bookings_per_day: 3)
      view = open_editor(conn, meeting_type)
      error = "#meeting-type-booking-limits-max_bookings_per_day-error"

      change_cap(view, "max_bookings_per_day", "2.5")
      change_cap(view, "max_bookings_per_week", "10")

      assert stored_caps(meeting_type) == {3, 10, nil}
      assert has_element?(view, error, "must be a whole number")
      assert render(view) =~ "Unsaved changes"

      change_cap(view, "max_bookings_per_day", "2")

      assert stored_caps(meeting_type) == {2, 10, nil}
      refute has_element?(view, error)
      assert render(view) =~ "All changes saved"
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
