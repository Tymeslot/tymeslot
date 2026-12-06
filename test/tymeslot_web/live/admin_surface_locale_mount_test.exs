defmodule TymeslotWeb.AdminSurfaceLocaleMountTest do
  @moduledoc """
  The auth pages and the host's meeting-request page mount the admin variant
  of `TymeslotWeb.Hooks.LocaleHook`, so a booking-only `?locale=` is refused
  on the connected mount as well as by `LocalePlug` on the dead render: the
  live page speaks the admin default instead.
  """

  # Not async: puts a booking-only locale and the surface defaults into the
  # app env.
  use TymeslotWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Tymeslot.ConfigTestHelpers, only: [with_config: 3]
  import Tymeslot.LocaleTestHelpers

  @moduletag :i18n
  @moduletag :live
  @moduletag sync: :app_env

  setup :with_booking_only_dutch

  setup do
    with_config(:tymeslot, :admin_default_locale, "de")
    with_config(:tymeslot, :booking_default_locale, "fr")
  end

  # `msgid` in the admin default, German. Anchored against the msgid itself, so
  # a missing translation cannot make the assertion vacuous.
  defp in_admin_default(domain, msgid) do
    translated =
      Gettext.with_locale(TymeslotWeb.Gettext, "de", fn ->
        Gettext.dgettext(TymeslotWeb.Gettext, domain, msgid)
      end)

    refute translated == msgid
    translated
  end

  test "the auth pages refuse a booking-only ?locale= on the connected mount", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/auth/login?locale=nl")

    assert html =~ in_admin_default("auth", "Log in")
  end

  test "the meeting-request page refuses a booking-only ?locale= on the connected mount",
       %{conn: conn} do
    {:ok, _view, html} = live(conn, "/meeting-request/not-a-token?locale=nl")

    assert html =~ in_admin_default("dashboard_booking_requests", "Link not recognised")
  end
end
