defmodule TymeslotWeb.Dashboard.VideoSettings.NewAccountVideoHostTest do
  @moduledoc """
  A new account connecting a custom video link to an unknown host, on a
  deployment that restricts new accounts, is told why in the connect dialog
  and nothing is saved; a link to a known meeting service connects.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :video
  @moduletag :security

  import Tymeslot.AuthTestHelpers
  import Tymeslot.Factory
  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 2]

  alias Plug.Test
  alias Tymeslot.Integrations.Video.VideoIntegrationSchema
  alias Tymeslot.Repo

  setup %{conn: conn} do
    with_scoped_config(:tymeslot, restrict_new_account_video_hosts: true)

    user = insert(:user, onboarding_completed_at: DateTime.utc_now())
    insert(:profile, user: user)
    conn = conn |> Test.init_test_session(%{}) |> fetch_session() |> log_in_user(user)

    %{conn: conn}
  end

  test "an unknown host is refused with the reason", %{conn: conn} do
    html = submit_custom_link(conn, "https://login.example.net/room")

    assert html =~ "While your account is new, video links can only point to a well-known"
    assert Repo.all(VideoIntegrationSchema) == []
  end

  test "a known meeting service connects", %{conn: conn} do
    submit_custom_link(conn, "https://meet.google.com/abc-defg-hij")

    assert [%{custom_meeting_url: "https://meet.google.com/abc-defg-hij"}] =
             Repo.all(VideoIntegrationSchema)
  end

  defp submit_custom_link(conn, url) do
    {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")

    view
    |> element("button[phx-click='setup_provider'][phx-value-provider='custom']")
    |> render_click()

    view
    |> form("#custom-video-config-modal form", %{
      "integration" => %{"name" => "My link", "custom_meeting_url" => url}
    })
    |> render_submit()
  end
end
