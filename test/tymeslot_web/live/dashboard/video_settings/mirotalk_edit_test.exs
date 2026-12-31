defmodule TymeslotWeb.Dashboard.VideoSettings.MiroTalkEditTest do
  @moduledoc """
  Editing a MiroTalk integration from the dashboard: a changed API key or
  address is tried against the server before it is saved, entering the key of
  an integration that needs reconnecting is the reconnect, and the card shows
  each edit at once. Also the health check that asks for that reconnect.
  """

  use TymeslotWeb.LiveCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :video
  @moduletag :integrations
  @moduletag :live

  import Mox
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.HealthCheck
  alias Tymeslot.Integrations.Video
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.VideoRoomWorker

  @server "https://miro.example.org"
  @stored_key "stored-api-key-123456"
  @new_key "new-api-key-1234567"

  setup :verify_on_exit!
  setup :setup_dashboard_user

  setup %{user: user} do
    integration =
      insert(:video_integration,
        user: user,
        provider: "mirotalk",
        name: "Team Room",
        base_url: @server,
        api_key_encrypted: Encryption.encrypt(@stored_key)
      )

    %{integration: integration}
  end

  test "saves a new API key the server accepts", %{
    conn: conn,
    user: user,
    integration: integration
  } do
    server_answers(@server, @new_key, 200)

    conn |> open_dashboard() |> edit(integration, %{api_key: @new_key})

    assert {:ok, %{api_key: @new_key}} = Video.get_integration(user.id, integration.id)
  end

  test "keeps the stored API key and says why when the server refuses the new one", %{
    conn: conn,
    user: user,
    integration: integration
  } do
    server_answers(@server, @new_key, :refused)

    view = conn |> open_dashboard() |> edit(integration, %{api_key: @new_key})

    assert has_element?(view, "#edit-video-integration-form .form-field-error", "Invalid API key")

    # The refused key was never the stored one, so nothing needs reconnecting.
    assert {:ok, %{api_key: @stored_key, needs_reauth: false}} =
             Video.get_integration(user.id, integration.id)
  end

  test "tries a new address before saving it", %{conn: conn, user: user, integration: integration} do
    server_answers("https://moved.example.org", @stored_key, 404)

    view =
      conn
      |> open_dashboard()
      |> edit(integration, %{base_url: "https://moved.example.org", api_key: @stored_key})

    assert has_element?(view, "#edit-video-integration-form .form-field-error", "base URL")
    assert {:ok, %{base_url: @server}} = Video.get_integration(user.id, integration.id)
  end

  # The form asks for the key on every save. No request is expected, so a
  # rename works while the server is down; the second one follows while the
  # first one's flash is still up.
  test "renames without contacting the server, and the card shows each rename", %{
    conn: conn,
    integration: integration
  } do
    view = open_dashboard(conn)

    for name <- ["First rename", "Second rename"] do
      edit(view, integration, %{name: name, api_key: @stored_key})
      assert has_element?(view, "[data-tab-panel='video'] h2", name)
    end
  end

  test "a health check that finds the key refused asks for a reconnect, which entering it again is",
       %{conn: conn, user: user, integration: integration} do
    start_time = DateTime.add(DateTime.utc_now(:second), 1, :day)

    meeting =
      insert(:meeting,
        organizer_user_id: user.id,
        video_integration_id: integration.id,
        video_room_id: nil,
        start_time: start_time,
        end_time: DateTime.add(start_time, 30, :minute)
      )

    server_answers(@server, @stored_key, :refused)
    HealthCheck.perform_single_check(:video, integration.id)

    assert {:ok, %{needs_reauth: true}} = Video.get_integration(user.id, integration.id)

    assert_enqueued(
      worker: EmailWorker,
      args: %{"action" => "send_integration_reauth_notification"}
    )

    server_answers(@server, @stored_key, 200)
    conn |> open_dashboard() |> edit(integration, %{api_key: @stored_key})

    assert {:ok, %{needs_reauth: false}} = Video.get_integration(user.id, integration.id)
    assert_enqueued(worker: VideoRoomWorker, args: %{"meeting_id" => meeting.id})
  end

  describe "an API key that can no longer be read" do
    setup %{integration: integration} do
      integration
      |> Changeset.change(api_key_encrypted: :crypto.strong_rand_bytes(40), needs_reauth: true)
      |> Repo.update!()

      :ok
    end

    test "is replaced by the one entered", %{conn: conn, user: user, integration: integration} do
      server_answers(@server, @new_key, 200)

      conn |> open_dashboard() |> edit(integration, %{api_key: @new_key})

      assert {:ok, %{api_key: @new_key, needs_reauth: false}} =
               Video.get_integration(user.id, integration.id)
    end

    test "does not keep the connection from being switched off and on", %{
      user: user,
      integration: integration
    } do
      for active? <- [false, true] do
        assert {:ok, %{is_active: ^active?}} =
                 Video.set_integration_active(user.id, integration.id, active?)

        assert %{is_active: ^active?, needs_reauth: true} = Repo.reload!(integration)
      end
    end

    test "stays in place, still to be reconnected, when the server refuses the new one", %{
      conn: conn,
      user: user,
      integration: integration
    } do
      server_answers(@server, @new_key, :refused)

      view = conn |> open_dashboard() |> edit(integration, %{api_key: @new_key})

      assert has_element?(
               view,
               "#edit-video-integration-form .form-field-error",
               "Invalid API key"
             )

      assert {:error, :requires_reencryption, %{needs_reauth: true}} =
               Video.get_integration(user.id, integration.id)
    end
  end

  # MiroTalk refuses a wrong key with a 403, never a 401.
  defp server_answers(server, api_key, :refused),
    do: server_answers(server, api_key, 403, ~s({"error":"Unauthorized!"}))

  defp server_answers(server, api_key, status), do: server_answers(server, api_key, status, "{}")

  defp server_answers(server, api_key, status, body) do
    url = server <> "/api/v1/meeting"

    expect(HTTPClientMock, :post, fn ^url, _body, headers, _opts ->
      assert {"authorization", api_key} in headers
      {:ok, %Req.Response{status: status, body: body}}
    end)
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
