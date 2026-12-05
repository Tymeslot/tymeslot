defmodule TymeslotWeb.Plugs.LocalePlugBookingOnlyTest do
  @moduledoc """
  `LocalePlug` checks every source against its pipeline's surface: a
  booking-only locale is applied, and remembered, on a booking page, never on
  the dashboard.
  """

  # Not async: puts a booking-only locale into the app env.
  use TymeslotWeb.ConnCase, async: false

  @moduletag :i18n
  @moduletag :plugs
  @moduletag sync: :app_env

  import Tymeslot.LocaleTestHelpers

  alias TymeslotWeb.Plugs.LocalePlug

  setup :with_booking_only_dutch

  test "a booking-only ?locale= is ignored on the dashboard", %{conn: conn} do
    conn =
      conn
      |> Map.put(:params, %{"locale" => "nl"})
      |> fetch_session()
      |> put_req_header("accept-language", "nl, de")
      |> LocalePlug.call(surface: :admin, prefer_user_locale: true)

    assert conn.assigns.locale == "de"
    assert conn.assigns.locale_choice == nil
    assert conn.assigns.browser_locales == ["de"]
    assert get_session(conn, :chosen_locale) == nil
    assert get_session(conn, :booking_chosen_locale) == nil
  end

  test "a booking-only locale remembered by a booking page is not the dashboard's pick",
       %{conn: conn} do
    conn =
      conn
      |> init_test_session(%{booking_chosen_locale: "nl", chosen_locale: "nl"})
      |> Map.put(:params, %{})
      |> put_req_header("accept-language", "de")
      |> LocalePlug.call(surface: :admin)

    assert conn.assigns.locale == "de"
    assert conn.assigns.locale_choice == nil
  end

  test "a booking-only ?locale= is applied on a booking page", %{conn: conn} do
    conn =
      conn
      |> Map.put(:params, %{"locale" => "nl"})
      |> fetch_session()
      |> put_req_header("accept-language", "de")
      |> LocalePlug.call(surface: :booking)

    assert conn.assigns.locale == "nl"
    assert conn.assigns.locale_choice == "nl"
    assert get_session(conn, :booking_chosen_locale) == "nl"
    assert get_session(conn, :chosen_locale) == nil
  end

  test "a booking page applies a booking-only browser language", %{conn: conn} do
    conn =
      conn
      |> Map.put(:params, %{})
      |> fetch_session()
      |> put_req_header("accept-language", "nl-BE, de")
      |> LocalePlug.call(surface: :booking)

    assert conn.assigns.locale == "nl"
    assert conn.assigns.browser_locales == ["nl", "de"]
  end
end
