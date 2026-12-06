defmodule TymeslotWeb.E2E.AdminPhoneTest do
  @moduledoc """
  The admin pages on a phone, in German, whose labels run longest: nothing
  reaches past the screen's right edge on the narrowest phone (the header's
  back link and user menu), nor in a landscape phone, where the support card
  lays its asks in three columns. A page wider than the screen widens the
  layout viewport, and a dialog then centres on the wider page; the delete
  dialog's Cancel must stay on screen.
  """
  use TymeslotWeb.BrowserCase, async: false

  import Tymeslot.AppSettingsEnvHelpers, only: [restore_app_settings_env: 1]

  alias Tymeslot.AppSettings

  @moduletag :e2e
  @moduletag :infrastructure
  @moduletag sync: :browser

  setup :restore_app_settings_env

  setup do
    # The support card's "Set up alerts" ask, the longest of its links, shows
    # while alerts are off.
    {:ok, _settings} = AppSettings.update(%{admin_alerts_enabled: false, admin_alert_email: nil})
    Application.put_env(:tymeslot, :enable_admin_ui, true)
    :ok
  end

  test "an admin tab fits the narrowest phone and a landscape one", %{conn: conn} do
    {conn, _admin} = log_in_admin(conn)

    for {width, height} <- [{320, 844}, {667, 375}] do
      conn
      |> resize_window(width, height)
      |> visit("/admin/general")
      |> wait_for_live()
      |> assert_has("#support-report a", text: "Benachrichtigungen einrichten")
      |> assert_no_horizontal_overflow("/admin/general at #{width}px")
    end
  end

  test "the delete dialog's Cancel is on the narrowest phone's screen", %{conn: conn} do
    {conn, _admin} = log_in_admin(conn)
    other = create_onboarded_user(%{email: "leaving@example.com"})

    conn =
      conn
      |> resize_window(320, 844)
      |> visit("/admin/users")
      |> wait_for_live()
      |> assert_no_horizontal_overflow("/admin/users at 320px")
      |> click("button[phx-click='request_delete'][phx-value-id='#{other.id}']")
      |> assert_has("#confirm-delete-user-modal")

    assert evaluate_script(conn, """
             const cancel = [...document.querySelectorAll("#confirm-delete-user-modal button")]
               .find((b) => (b.getAttribute("phx-click") || "").includes("cancel_pending_action"));
             const r = cancel.getBoundingClientRect();
             return r.left >= 0 && r.right <= window.innerWidth &&
               document.documentElement.scrollWidth <= window.innerWidth;
           """)
  end

  defp log_in_admin(conn),
    do:
      log_in_via_browser(conn, %{
        is_admin: true,
        locale: "de",
        dashboard_tour_seen_at: DateTime.utc_now(:second)
      })
end
