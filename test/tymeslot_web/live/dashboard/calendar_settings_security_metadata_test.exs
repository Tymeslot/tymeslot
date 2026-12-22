defmodule TymeslotWeb.Dashboard.CalendarSettingsSecurityMetadataTest do
  @moduledoc """
  What the calendar settings log about a form names who submitted it: the
  account, the address and the user agent.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :calendar
  @moduletag :security
  @moduletag :live

  import Tymeslot.DashboardTestHelpers

  alias Tymeslot.Test.LogCapture

  setup :setup_dashboard_user

  test "a connection form's check is logged with the account and the client",
       %{conn: conn, user: user} do
    conn = put_req_header(conn, "user-agent", "settings-browser/1.0")
    {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

    view
    |> element("button[phx-click='connect_provider'][phx-value-provider='caldav']")
    |> render_click()

    LogCapture.with_capture([scope: :test], fn ->
      view
      |> element("#calendar-discovery-form-caldav input[name='integration[name]']")
      |> render_blur(%{"value" => "javascript:Work"})
    end)

    event = LogCapture.await_log("Suspicious input sanitised")

    assert %{user_id: user_id, ip_address: "127.0.0.0/24", user_agent: "settings-browser/1.0"} =
             event.meta

    assert user_id == user.id
  end
end
