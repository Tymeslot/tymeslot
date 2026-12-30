defmodule TymeslotWeb.Dashboard.VideoSettings.CustomLinkEditTest do
  @moduledoc """
  Editing a custom video link from the dashboard when the one stored is longer
  than a new one may be. The form submits it again with every save.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :video
  @moduletag :integrations
  @moduletag :live

  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Integrations.Video

  @stored String.pad_trailing("https://meet.example.org/", 1001, "a")

  setup :setup_dashboard_user

  setup %{conn: conn, user: user} do
    integration =
      insert(:video_integration,
        user: user,
        provider: "custom",
        name: "Team Room",
        custom_meeting_url: @stored
      )

    {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")

    view
    |> element(
      "button[phx-click='show'][phx-value-id='#{integration.id}'][phx-target='#edit-video-modal']"
    )
    |> render_click()

    %{view: view, integration: integration}
  end

  test "it can be renamed", %{view: view, user: user, integration: integration} do
    view
    |> form("#edit-video-integration-form", integration: %{name: "Renamed"})
    |> render_submit()

    assert {:ok, %{name: "Renamed", custom_meeting_url: @stored}} =
             Video.get_integration(user.id, integration.id)
  end

  test "another link as long is refused", %{view: view, user: user, integration: integration} do
    view
    |> form("#edit-video-integration-form",
      integration: %{name: "Renamed", custom_meeting_url: @stored <> "b"}
    )
    |> render_submit()

    assert has_element?(view, "#edit-video-integration-form .form-field-error", "1000 characters")

    assert {:ok, %{name: "Team Room", custom_meeting_url: @stored}} =
             Video.get_integration(user.id, integration.id)
  end
end
