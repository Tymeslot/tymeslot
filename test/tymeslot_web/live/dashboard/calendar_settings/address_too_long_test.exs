defmodule TymeslotWeb.Dashboard.CalendarSettings.AddressTooLongTest do
  @moduledoc """
  A calendar server that answers at an address too long to store: the form that
  connects it says how long the address may be, and nothing is saved.
  """

  # Not async: Mox runs in global mode, so the circuit-breaker processes the
  # discovery spawns see the HTTP stub.
  use TymeslotWeb.LiveCase, async: false

  @moduletag :live
  @moduletag :calendar
  @moduletag :integrations
  @moduletag sync: :mox_global

  import Mox
  import Tymeslot.DashboardTestHelpers

  alias Tymeslot.ExchangeFixtures
  alias Tymeslot.Factory
  alias Tymeslot.Integrations.Calendar

  @message "Server URL: should be at most 255 character(s)"

  @propfind_response """
  <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
    <D:response>
      <D:href>/calendars/user/work/</D:href>
      <D:propstat>
        <D:prop>
          <D:displayname>Work</D:displayname>
          <D:resourcetype><D:collection/><C:calendar/></D:resourcetype>
        </D:prop>
        <D:status>HTTP/1.1 200 OK</D:status>
      </D:propstat>
    </D:response>
  </D:multistatus>
  """

  setup :set_mox_global
  setup :verify_on_exit!
  setup :setup_dashboard_user

  test "the CalDAV form names the limit", %{conn: conn, user: user} do
    stub(Tymeslot.HTTPClientMock, :request, fn _method, _url, _body, _headers, _opts ->
      {:ok, %Req.Response{status: 207, body: @propfind_response}}
    end)

    view = open_form(conn, "caldav")

    connect(view, "#calendar-discovery-form-caldav", "#calendar-integration-form-caldav", %{
      "name" => "Work",
      "url" => String.pad_trailing("https://caldav.example.com/", 300, "a"),
      "username" => "user",
      "password" => "pass"
    })

    assert has_element?(view, "#calendar-integration-form-caldav", @message)
    assert Calendar.list_integrations(user.id) == []
  end

  describe "the Exchange form" do
    setup do
      stub(Tymeslot.HTTPClientMock, :post, fn _url, body, _headers, _opts ->
        folders = ExchangeFixtures.find_folder_response()
        response = ExchangeFixtures.discovery_response(body, folders, %{})
        {:ok, %Req.Response{status: 200, body: response}}
      end)

      :ok
    end

    test "names the limit", %{conn: conn, user: user} do
      view = open_form(conn, "exchange")
      connect_exchange(view, String.pad_trailing("https://mail.example.com/EWS/", 300, "a"))

      assert has_element?(view, "#exchange-integration-form", @message)
      assert Calendar.list_integrations(user.id) == []
    end

    test "says that the mailbox is connected already", %{conn: conn, user: user} do
      url = "https://mail.example.com/EWS/Exchange.asmx"
      insert_exchange(user, url)

      view = open_form(conn, "exchange")
      connect_exchange(view, url)

      assert has_element?(view, "#exchange-integration-form", "already exists")
      assert [_the_first] = Calendar.list_integrations(user.id)
    end
  end

  defp insert_exchange(user, url) do
    Factory.insert(:calendar_integration,
      user: user,
      provider: "exchange",
      base_url: url,
      provider_account_id: "#{url}||sam@example.com"
    )
  end

  defp open_form(conn, provider) do
    {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

    view
    |> element("button[phx-click='connect_provider'][phx-value-provider='#{provider}']")
    |> render_click()

    view
  end

  defp connect_exchange(view, url) do
    connect(view, "#exchange-discovery-form", "#exchange-integration-form", %{
      "name" => "Office",
      "url" => url,
      "username" => "sam@example.com",
      "password" => "secret",
      "mailbox" => "sam@example.com"
    })
  end

  defp connect(view, discovery_form, selection_form, params) do
    view |> form(discovery_form, %{"integration" => params}) |> render_submit()
    render_async(view, 2000)
    view |> form(selection_form) |> render_submit()
    render_async(view, 2000)
  end
end
