defmodule TymeslotWeb.RouterGuestPipelineTest do
  @moduledoc """
  The token pages a guest opens from a link run on `:guest_browser`, which
  resolves the locale on the booking surface, so a booking-only language
  reaches them. The auth pages beside them stay on the admin surface.

  Each request goes through the matched route's pipelines only
  (`bypass_through/2`), so the locale read is the one the pipeline resolved,
  before any page assigns its own (a verification page with a valid token
  speaks the booking's language, whatever the request asked for).
  """

  # Not async: puts a booking-only locale into the app env.
  use TymeslotWeb.ConnCase, async: false

  import Tymeslot.AuthTestHelpers, only: [log_in_user: 2]
  import Tymeslot.Factory, only: [insert: 2]
  import Tymeslot.LocaleTestHelpers

  @moduletag :i18n
  @moduletag :bookings
  @moduletag sync: :app_env

  setup :with_booking_only_dutch

  setup %{conn: conn} do
    conn =
      conn
      |> bypass_through(TymeslotWeb.Router)
      |> put_req_header("accept-language", "nl, de")

    %{conn: conn}
  end

  for {method, path} <- [
        get: "/verify-booking/a-token",
        get: "/guest/a-token/accept",
        post: "/guest/a-token/accept",
        get: "/seat/a-token/cancel",
        post: "/seat/a-token/cancel",
        get: "/seat/a-token/reschedule",
        get: "/invite/a-token"
      ] do
    test "#{method |> Atom.to_string() |> String.upcase()} #{path} resolves on the booking surface",
         %{conn: conn} do
      conn = dispatch(conn, @endpoint, unquote(method), unquote(path))

      assert conn.assigns.locale == "nl"
    end
  end

  test "the auth pages stay on the admin surface", %{conn: conn} do
    conn = get(conn, "/auth/login")

    assert conn.assigns.locale == "de"
  end

  test "a host's meeting request stays on the admin surface", %{conn: conn} do
    conn = get(conn, "/meeting-request/a-token")

    assert conn.assigns.locale == "de"
  end

  describe "a signed-in user's saved language" do
    setup %{conn: conn} do
      user = insert(:user, locale: "de")

      conn =
        conn
        |> log_in_user(user)
        |> put_req_header("accept-language", "fr")

      %{conn: conn, user: user}
    end

    test "is ignored on a guest token page, which follows the request", %{conn: conn, user: user} do
      conn = get(conn, "/guest/a-token/accept")

      assert conn.assigns.current_user.id == user.id
      assert conn.assigns.locale == "fr"
    end

    test "still wins on the app's own pages", %{conn: conn} do
      conn = get(conn, "/email-change/a-token")

      assert conn.assigns.locale == "de"
    end
  end
end
