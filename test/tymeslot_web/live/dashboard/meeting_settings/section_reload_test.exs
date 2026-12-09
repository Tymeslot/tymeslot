defmodule TymeslotWeb.Dashboard.MeetingSettings.SectionReloadTest do
  @moduledoc """
  When the meeting settings section reads its data again: after a change to
  what it shows, and not when the dashboard's saving flag flips.
  """
  use TymeslotWeb.LiveCase, async: true

  @moduletag :meeting_types
  @moduletag :live

  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Test.TelemetryCapture

  setup :setup_dashboard_user

  test "a save reads it again, the saving indicator going out does not", %{
    conn: conn,
    user: user
  } do
    type = insert(:meeting_type, user: user, name: "Strategy Session", is_active: true)
    {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")

    view
    |> element("[phx-click='toggle_type'][phx-value-id='#{type.id}']")
    |> render_click()

    render(view)
    assert %{saving: true, saving_gen: gen} = :sys.get_state(view.pid).socket.assigns

    ref = TelemetryCapture.attach([[:tymeslot, :repo, :query]])
    send(view.pid, {:hide_saving, gen})
    render(view)

    refute :sys.get_state(view.pid).socket.assigns.saving
    refute_received {[:tymeslot, :repo, :query], ^ref, _measurements, _metadata}

    # The same capture sees a reload, so the silence above means something.
    send(view.pid, {:meeting_type_changed})
    render(view)

    assert_received {[:tymeslot, :repo, :query], ^ref, _measurements, %{source: "meeting_types"}}
  end

  for message <- [:profile_updated, :integration_added, :integration_updated] do
    test "#{message} reads it again", %{conn: conn, user: user, profile: profile} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")
      insert(:meeting_type, user: user, name: "Strategy Session")
      refute render(view) =~ "Strategy Session"

      payload = if unquote(message) == :profile_updated, do: profile, else: :video
      send(view.pid, {unquote(message), payload})
      render(view)

      assert render(view) =~ "Strategy Session"
    end
  end
end
