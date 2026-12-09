defmodule TymeslotWeb.Dashboard.MeetingSettings.SeriesConflictsTest do
  @moduledoc """
  The meeting type editor's switches that a series rules out
  (`Tymeslot.MeetingTypes.SeriesSettings.conflicts/1`): each renders disabled
  with the reason, a stale or forged event does not get past the server, and
  the form goes on saving. Turning one off stays possible on a type that
  already holds both.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :meeting_types
  @moduletag :live

  import Phoenix.LiveViewTest
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Features.DefaultAccessChecker
  alias Tymeslot.MeetingTypes

  @paid_group "Paid group meeting types cannot be booked as a series."
  @fixed_dates "Meeting types with fixed dates can offer a series only as sessions the booker picks."

  setup :setup_dashboard_user

  setup %{user: user} do
    with_scoped_config(:tymeslot,
      feature_access_checker: DefaultAccessChecker,
      meeting_payments_enabled: true
    )

    insert(:connect_account, user: user, charges_enabled: true, default_currency: "usd")
    venue = insert(:venue, user: user, name: "Main Hall")
    {:ok, locations: [in_person_location([venue])]}
  end

  defp insert_series(%{user: user, locations: locations}, mode, attrs) do
    insert(
      :meeting_type,
      [
        user: user,
        locations: locations,
        series_mode: mode,
        series_frequency: if(mode == :recurring, do: :weekly),
        series_min_occurrences: 4,
        series_max_occurrences: 4
      ] ++ attrs
    )
  end

  defp edit(conn, meeting_type) do
    {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")

    view
    |> element("button[phx-click='edit_type'][phx-value-id='#{meeting_type.id}']")
    |> render_click()

    view
  end

  defp forge(view, meeting_type, event) do
    view
    |> with_target("#meeting-type-form-wrapper-meeting-type-form-edit-#{meeting_type.id}")
    |> render_click(event, %{})
  end

  defp reload(meeting_type),
    do: MeetingTypes.get_meeting_type(meeting_type.id, meeting_type.user_id)

  # `toggle` is the start of the switch's id.
  defp assert_ruled_out(view, toggle, reason) do
    assert has_element?(view, "[id^='#{toggle}'][disabled]")
    refute has_element?(view, "[id^='#{toggle}'][checked]")
    assert has_element?(view, "[id^='#{toggle}'][id$='-reason']", reason)
  end

  defp assert_still_saves(view, meeting_type) do
    view
    |> element("input[name='meeting_type[name]']")
    |> render_change(%{"meeting_type" => %{"name" => "Renamed course"}})

    assert reload(meeting_type).name == "Renamed course"
    assert has_element?(view, "[aria-live='polite']", "All changes saved")
  end

  for {toggle, event, mode, attrs, reason} <- [
        {"fixed-dates-toggle", "toggle_fixed_dates", :recurring, [], @fixed_dates},
        {"payment-required-toggle", "toggle_payment_required", :flexible, [max_participants: 5],
         @paid_group},
        {"group-bookings-toggle", "toggle_group_bookings", :flexible,
         [payment_required: true, price_cents: 2500], @paid_group},
        {"requires-email-verification-toggle", "toggle_requires_email_verification", :recurring,
         [],
         "Meeting types that ask invitees to confirm their email cannot be booked as a series."}
      ] do
    test "#{event} is refused on a #{mode} series, which goes on saving",
         %{conn: conn} = context do
      meeting_type = insert_series(context, unquote(mode), unquote(attrs))
      view = edit(conn, meeting_type)

      assert_ruled_out(view, unquote(toggle), unquote(reason))

      forge(view, meeting_type, unquote(event))

      assert_ruled_out(view, unquote(toggle), unquote(reason))
      assert_still_saves(view, meeting_type)
    end
  end

  test "a series cannot be made invitation-only", %{conn: conn} = context do
    view = edit(conn, insert_series(context, :flexible, []))

    assert_ruled_out(
      view,
      "meeting-type-invitation-only-toggle",
      "Invitation-only meeting types cannot be booked as a series."
    )
  end

  test "what a series allows stays available", %{conn: conn} = context do
    meeting_type = insert_series(context, :flexible, [])
    view = edit(conn, meeting_type)

    view |> element("input[phx-click='toggle_fixed_dates']") |> render_click()
    view |> element("input[phx-click='toggle_group_bookings']") |> render_click()

    assert %{fixed_dates: true, max_participants: limit} = reload(meeting_type)
    assert limit > 1
  end

  test "switching the series off frees the switches", %{conn: conn} = context do
    meeting_type = insert_series(context, :recurring, [])
    view = edit(conn, meeting_type)

    view |> element("input[phx-value-series_action='toggle']") |> render_click()
    view |> element("input[phx-click='toggle_fixed_dates']") |> render_click()

    assert %{series_mode: nil, fixed_dates: true} = reload(meeting_type)
  end

  # A factory insert skips the rule, as a row older than it would.
  for {event, mode, attrs, saved} <- [
        {"toggle_fixed_dates", :recurring, [fixed_dates: true], %{fixed_dates: false}},
        {"toggle_payment_required", :flexible,
         [max_participants: 5, payment_required: true, price_cents: 2500],
         %{payment_required: false}},
        {"toggle_group_bookings", :flexible,
         [max_participants: 5, payment_required: true, price_cents: 2500], %{max_participants: 1}}
      ] do
    test "a type already holding both can leave it with #{event}", %{conn: conn} = context do
      meeting_type = insert_series(context, unquote(mode), unquote(attrs))
      view = edit(conn, meeting_type)

      view |> element("input[phx-click='#{unquote(event)}']:not([disabled])") |> render_click()

      saved = unquote(Macro.escape(saved))
      assert Map.take(reload(meeting_type), Map.keys(saved)) == saved
    end
  end
end
