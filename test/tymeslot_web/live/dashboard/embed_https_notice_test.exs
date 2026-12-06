defmodule TymeslotWeb.Live.Dashboard.EmbedHttpsNoticeTest do
  @moduledoc """
  The ALTCHA widget runs only in a secure context, and a frame inside a page
  served over plain HTTP is not one, so while ALTCHA guards the booking form
  the embed settings tell the host to embed only on HTTPS websites.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :live
  @moduletag :security
  @moduletag :dashboard

  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]
  import Tymeslot.DashboardTestHelpers

  setup :setup_dashboard_user

  test "shows the HTTPS notice while ALTCHA guards the booking form", %{conn: conn} do
    with_scoped_config(:tymeslot, :captcha, provider: "altcha", booking_enabled: true)

    assert has_element?(security_tab(conn), "[data-testid='embed-https-required']")
  end

  test "leaves it out when the booking form has no ALTCHA check", %{conn: conn} do
    with_scoped_config(:tymeslot, :captcha, provider: "altcha", booking_enabled: false)
    refute has_element?(security_tab(conn), "[data-testid='embed-https-required']")

    with_scoped_config(:tymeslot, :captcha, provider: "recaptcha", booking_enabled: true)
    refute has_element?(security_tab(conn), "[data-testid='embed-https-required']")
  end

  defp security_tab(conn) do
    {:ok, view, _html} = live(conn, "/dashboard/embed")
    view |> element("button#embed-settings-tabs-tab-security") |> render_click()
    view
  end
end
