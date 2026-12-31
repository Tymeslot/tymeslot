defmodule TymeslotWeb.Dashboard.VideoSettings.OAuthRenameTest do
  @moduledoc """
  Renaming a connection made by signing in (Zoom, Google Meet, Microsoft
  Teams) from the dashboard, where the edit dialog offers the name alone; and
  the dialog showing a refusal that concerns no field of its own.
  """

  # async: false because SecurityLogger emits at :info while the suite pins the
  # primary Logger level above it, so one test lowers it globally.
  use TymeslotWeb.LiveCase, async: false

  @moduletag :video
  @moduletag :integrations
  @moduletag :live
  @moduletag sync: :logger

  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Integrations.Video
  alias Tymeslot.Test.LogCapture

  setup :setup_dashboard_user

  for provider <- ~w(zoom google_meet teams) do
    test "renames a #{provider} connection, and the card shows the new name", %{
      conn: conn,
      user: user
    } do
      integration =
        insert(:video_integration, user: user, provider: unquote(provider), name: "Old name")

      view = conn |> open_dashboard() |> edit(integration, %{name: "Team calls"})

      assert has_element?(view, "[data-tab-panel='video'] h2", "Team calls")
      refute has_element?(view, "#edit-video-integration-form")
      assert {:ok, %{name: "Team calls"}} = Video.get_integration(user.id, integration.id)
    end
  end

  test "says why a blank name is refused", %{conn: conn, user: user} do
    integration = insert(:zoom_video_integration, user: user, name: "Old name")

    view = conn |> open_dashboard() |> edit(integration, %{name: ""})

    assert has_element?(view, "#edit-video-integration-form .form-field-error", "name")
    assert {:ok, %{name: "Old name"}} = Video.get_integration(user.id, integration.id)
  end

  test "shows a refusal of an unknown provider for the whole form and logs it", %{
    conn: conn,
    user: user
  } do
    integration = insert(:video_integration, user: user, provider: "retired", name: "Old name")

    view =
      LogCapture.with_capture([logger_level: :info, scope: :test], fn ->
        conn |> open_dashboard() |> edit(integration, %{name: "Team calls"})
      end)

    assert has_element?(
             view,
             "#edit-video-integration-form [role='alert']",
             "Unknown video provider"
           )

    assert_received {:captured_log, %{meta: %{event_type: "video_integration_unknown_provider"}}}
  end

  defp open_dashboard(conn) do
    {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")
    view
  end

  defp edit(view, integration, params) do
    view
    |> element(
      "button[phx-click='show'][phx-value-id='#{integration.id}'][phx-target='#edit-video-modal']"
    )
    |> render_click()

    view |> form("#edit-video-integration-form", integration: params) |> render_submit()
    view
  end
end
