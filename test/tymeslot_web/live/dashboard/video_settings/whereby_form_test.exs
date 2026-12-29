defmodule TymeslotWeb.Dashboard.VideoSettings.WherebyFormTest do
  @moduledoc """
  Connecting Whereby from the dashboard, the message shown when Whereby
  refuses or cannot be reached, and the edit dialog, where a blank API key
  keeps the stored one.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :video
  @moduletag :integrations
  @moduletag :live

  import Mox
  import Tymeslot.AuthTestHelpers
  import Tymeslot.Factory

  alias Plug.Test
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Video

  setup :verify_on_exit!

  setup %{conn: conn} do
    user = insert(:user, onboarding_completed_at: DateTime.utc_now())
    _profile = insert(:profile, user: user)
    conn = conn |> Test.init_test_session(%{}) |> fetch_session() |> log_in_user(user)
    {:ok, conn: conn, user: user}
  end

  test "connects with an API key Whereby accepts", %{conn: conn, user: user} do
    whereby_answers({:ok, %Req.Response{status: 200, body: %{"results" => []}}})

    view = connect(conn)

    assert render(view) =~ "Video integration added successfully"

    assert [%{id: id, provider: "whereby"}] = Video.list_integrations(user.id)
    assert {:ok, %{api_key: "whereby-key-123456"}} = Video.get_integration(user.id, id)
  end

  for {failure, answer, message} <- [
        {"cannot be reached", {:error, %Req.TransportError{reason: :econnrefused}},
         "connection refused"},
        {"answers with a server error", {:ok, %Req.Response{status: 503, body: ""}}, "503"},
        {"refuses access", {:ok, %Req.Response{status: 403, body: ""}}, "403"},
        {"is rate limiting", {:ok, %Req.Response{status: 429, body: ""}},
         "Rate limited by Whereby"},
        {"refuses the key", {:ok, %Req.Response{status: 401, body: ""}},
         "Please check your API key"}
      ] do
    test "says why nothing was connected when Whereby #{failure}", %{conn: conn, user: user} do
      whereby_answers(unquote(Macro.escape(answer)))

      view = connect(conn)

      assert view |> element("#whereby-video-integration-form") |> render() =~ unquote(message)
      assert Video.list_integrations(user.id) == []
    end
  end

  test "flags a connected integration when the health check finds its key refused", %{user: user} do
    integration = insert(:whereby_video_integration, user: user, needs_reauth: false)
    whereby_answers({:ok, %Req.Response{status: 401, body: ""}})

    assert {:error, {:invalid_api_key, _message}} =
             Video.test_connection(user.id, integration.id)

    assert {:ok, %{needs_reauth: true}} = Video.get_integration(user.id, integration.id)
  end

  describe "edit dialog" do
    test "lets the browser submit a blank API key", %{conn: conn, user: user} do
      view = open_edit(conn, insert(:whereby_video_integration, user: user))

      assert has_element?(view, "#edit_whereby_api_key")
      refute has_element?(view, "#edit_whereby_api_key[required]")
    end

    test "renames and keeps the stored API key when the field is left blank", %{
      conn: conn,
      user: user
    } do
      integration = insert(:whereby_video_integration, user: user, needs_reauth: true)

      view = edit(conn, integration, %{name: "Client calls", api_key: ""})

      assert render(view) =~ "Integration updated successfully"

      # A rename proves nothing about the key, so the reconnect flag stays.
      assert {:ok, %{name: "Client calls", api_key: "whereby-key-123456", needs_reauth: true}} =
               Video.get_integration(user.id, integration.id)
    end

    test "takes a new API key after Whereby refused the old one", %{conn: conn, user: user} do
      integration = insert(:whereby_video_integration, user: user, needs_reauth: true)

      expect(HTTPClientMock, :get, fn _url, headers, _opts ->
        assert {"Authorization", "Bearer whereby-key-new-1"} in headers
        {:ok, %Req.Response{status: 200, body: %{"results" => []}}}
      end)

      edit(conn, integration, %{api_key: "whereby-key-new-1"})

      assert {:ok, %{api_key: "whereby-key-new-1", needs_reauth: false}} =
               Video.get_integration(user.id, integration.id)
    end

    test "takes a new API key when the stored one can no longer be read", %{
      conn: conn,
      user: user
    } do
      integration =
        insert(:whereby_video_integration,
          user: user,
          api_key_encrypted: :crypto.strong_rand_bytes(40),
          needs_reauth: true
        )

      whereby_answers({:ok, %Req.Response{status: 200, body: %{"results" => []}}})
      edit(conn, integration, %{api_key: "whereby-key-new-1"})

      assert {:ok, %{api_key: "whereby-key-new-1", needs_reauth: false}} =
               Video.get_integration(user.id, integration.id)
    end

    test "reconnects when the stored API key is entered again and works", %{
      conn: conn,
      user: user
    } do
      integration = insert(:whereby_video_integration, user: user, needs_reauth: true)
      whereby_answers({:ok, %Req.Response{status: 200, body: %{"results" => []}}})

      edit(conn, integration, %{api_key: "whereby-key-123456"})

      assert {:ok, %{needs_reauth: false}} = Video.get_integration(user.id, integration.id)
    end

    for {failure, answer, message} <- [
          {"refuses it", {:ok, %Req.Response{status: 401, body: ""}},
           "Please check your API key"},
          {"cannot be reached", {:error, %Req.TransportError{reason: :timeout}},
           "Connection timed out"}
        ] do
      test "keeps the stored key and says why when Whereby #{failure}", %{conn: conn, user: user} do
        integration = insert(:whereby_video_integration, user: user, needs_reauth: false)
        whereby_answers(unquote(Macro.escape(answer)))

        view = edit(conn, integration, %{api_key: "whereby-key-wrong"})

        assert view |> element("#edit-video-integration-form") |> render() =~ unquote(message)

        assert {:ok, %{api_key: "whereby-key-123456", needs_reauth: false}} =
                 Video.get_integration(user.id, integration.id)
      end
    end
  end

  defp whereby_answers(answer),
    do: expect(HTTPClientMock, :get, fn _url, _headers, _opts -> answer end)

  defp connect(conn) do
    {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")

    view
    |> element("button[phx-click='setup_provider'][phx-value-provider='whereby']")
    |> render_click()

    view
    |> form("#whereby-video-integration-form",
      integration: %{name: "My Whereby", api_key: "whereby-key-123456"}
    )
    |> render_submit()

    view
  end

  defp edit(conn, integration, params) do
    view = open_edit(conn, integration)
    view |> form("#edit-video-integration-form", integration: params) |> render_submit()
    view
  end

  defp open_edit(conn, integration) do
    {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")

    view
    |> element(
      "button[phx-click='show'][phx-value-id='#{integration.id}'][phx-target='#edit-video-modal']"
    )
    |> render_click()

    view
  end
end
