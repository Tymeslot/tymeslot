defmodule TymeslotWeb.Dashboard.MeetingTypeFormGuestLimitTest do
  @moduledoc """
  The meeting-type form's limit on the guests one booking may bring, driven
  through the form's own controls, and the note on a group type that guests
  take seats.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :meeting_types
  @moduletag :live

  import Phoenix.LiveViewTest
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Meetings.Guests
  alias Tymeslot.MeetingTypes

  setup :setup_dashboard_user

  defp edit(conn, meeting_type) do
    {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")

    view
    |> element("button[phx-click='edit_type'][phx-value-id='#{meeting_type.id}']")
    |> render_click()

    view |> element("#meeting-type-form-tabs-tab-booking") |> render_click()
    view
  end

  defp insert_type(user, attrs) do
    venue = insert(:venue, user: user)
    insert(:meeting_type, [user: user, locations: [in_person_location([venue])]] ++ attrs)
  end

  defp reload(user, id), do: MeetingTypes.get_meeting_type(id, user.id)

  test "limits the guests per booking, and takes the limit off again", %{conn: conn, user: user} do
    meeting_type = insert_type(user, allow_guests: true)
    view = edit(conn, meeting_type)

    view |> element("input[phx-click='toggle_guest_limit']") |> render_click()
    assert reload(user, meeting_type.id).max_guests_per_booking == 1

    view
    |> element("input[phx-change='change_guest_limit']")
    |> render_change(%{"meeting_type" => %{"guest_limit_input" => "3"}})

    assert reload(user, meeting_type.id).max_guests_per_booking == 3
    assert render(view) =~ "up to 3 guests"

    view |> element("input[phx-click='toggle_guest_limit']") |> render_click()
    assert reload(user, meeting_type.id).max_guests_per_booking == nil
  end

  test "asks for the guests' addresses until the host settles for a number", %{
    conn: conn,
    user: user
  } do
    meeting_type = insert_type(user, allow_guests: true)
    view = edit(conn, meeting_type)

    assert view |> element("[data-testid='guest-mode-hint']") |> render() =~
             "Each guest is emailed a confirmation"

    view |> element("#guest-mode button", "Just a number") |> render_click()

    assert reload(user, meeting_type.id).guest_mode == :number

    assert view |> element("[data-testid='guest-mode-hint']") |> render() =~
             "how many people are coming"

    view |> element("#guest-mode button", "Email addresses") |> render_click()
    assert reload(user, meeting_type.id).guest_mode == :email
  end

  test "keeps the choice of a number while other settings change", %{conn: conn, user: user} do
    meeting_type = insert_type(user, allow_guests: true, guest_mode: :number)
    view = edit(conn, meeting_type)

    view |> element("input[phx-click='toggle_guest_limit']") |> render_click()

    assert %{guest_mode: :number, max_guests_per_booking: 1} = reload(user, meeting_type.id)
  end

  test "offers the choice only while guests are allowed", %{conn: conn, user: user} do
    view = edit(conn, insert_type(user, allow_guests: false))

    refute has_element?(view, "#guest-mode")
  end

  test "clamps a limit outside its range", %{conn: conn, user: user} do
    meeting_type = insert_type(user, allow_guests: true, max_guests_per_booking: 2)
    view = edit(conn, meeting_type)

    view
    |> element("input[phx-change='change_guest_limit']")
    |> render_change(%{"meeting_type" => %{"guest_limit_input" => "50"}})

    assert reload(user, meeting_type.id).max_guests_per_booking == Guests.max_guests()
  end

  test "names the public page's default and how far a type may raise it", %{
    conn: conn,
    user: user
  } do
    view = edit(conn, insert_type(user, allow_guests: true))
    html = render(view)

    assert html =~ "Let invitees add up to #{Guests.default_booking_limit()} guests"
    assert html =~ "each booking may bring up to #{Guests.default_booking_limit()} guests"
    assert html =~ "or up to #{Guests.max_guests()}."
  end

  test "raises a type's limit above the public page's default", %{conn: conn, user: user} do
    meeting_type = insert_type(user, allow_guests: true)
    view = edit(conn, meeting_type)

    view |> element("input[phx-click='toggle_guest_limit']") |> render_click()

    view
    |> element("input[phx-change='change_guest_limit']")
    |> render_change(%{"meeting_type" => %{"guest_limit_input" => "#{Guests.max_guests()}"}})

    assert reload(user, meeting_type.id).max_guests_per_booking == Guests.max_guests()
    assert render(view) =~ "Let invitees add up to #{Guests.max_guests()} guests"
  end

  test "offers the limit only while guests are allowed", %{conn: conn, user: user} do
    view = edit(conn, insert_type(user, allow_guests: false))

    refute has_element?(view, "input[phx-click='toggle_guest_limit']")
  end

  test "says on a group type that guests take seats", %{conn: conn, user: user} do
    view = edit(conn, insert_type(user, allow_guests: true, max_participants: 10))
    assert has_element?(view, "[data-testid='guests-take-seats']")

    view = edit(conn, insert_type(user, allow_guests: true, name: "Solo talk"))
    refute has_element?(view, "[data-testid='guests-take-seats']")
  end
end
