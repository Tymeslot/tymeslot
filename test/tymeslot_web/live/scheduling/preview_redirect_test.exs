defmodule TymeslotWeb.Live.Scheduling.PreviewRedirectTest do
  @moduledoc """
  A host previewing their booking page is redirected when a meeting type
  cannot be shown, or when the booking step is opened with nothing selected.
  The page they land on has to stay their preview: on the live page a test
  booking is stored and emailed, and an extra page not yet published does not
  open at all.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :scheduling
  @moduletag :live

  import Tymeslot.Factory

  alias Tymeslot.BookingTestHelpers
  alias TymeslotWeb.Live.Scheduling.PreviewToken

  @username "preview-redirect-host"

  setup do
    %{user: user, profile: profile} =
      BookingTestHelpers.seed_booking_account("1", @username, "Etc/UTC")

    %{user: user, profile: profile, token: PreviewToken.sign(user.id)}
  end

  defp redirected_from(conn, path, token) do
    query = URI.encode_query(preview: "true", preview_token: token)
    assert {:error, {:redirect, %{to: to}}} = live(conn, "#{path}?#{query}")
    to
  end

  defp preview_params(to) do
    (URI.parse(to).query || "") |> URI.decode_query() |> Map.take(["preview", "preview_token"])
  end

  @tag :capture_log
  test "a refused meeting type leaves the host in their preview", %{conn: conn, token: token} do
    to = redirected_from(conn, "/#{@username}/no-such-type", token)

    assert URI.parse(to).path == "/" <> @username
    assert preview_params(to) == %{"preview" => "true", "preview_token" => token}

    {:ok, view, _html} = live(conn, to)
    assert :sys.get_state(view.pid).socket.assigns.owner_preview
  end

  @tag :capture_log
  test "a booking step with nothing selected leaves the host in their preview", %{
    conn: conn,
    user: user,
    token: token
  } do
    insert(:meeting_type, user: user, name: "Intro", slug: "intro", is_active: true)

    to = redirected_from(conn, "/#{@username}/intro/book", token)

    assert URI.parse(to).path == "/#{@username}/intro"
    assert preview_params(to) == %{"preview" => "true", "preview_token" => token}
  end

  @tag :capture_log
  test "a refused type on an unpublished page returns to that page", %{
    conn: conn,
    profile: profile,
    token: token
  } do
    insert(:booking_page, profile: profile, slug: "draft-page")

    to = redirected_from(conn, "/#{@username}/draft-page/no-such-type", token)

    assert URI.parse(to).path == "/#{@username}/draft-page"
    assert {:ok, _view, _html} = live(conn, to)
  end

  @tag :capture_log
  test "a visitor's redirect claims no preview", %{conn: conn} do
    assert {:error, {:redirect, %{to: to}}} = live(conn, "/#{@username}/no-such-type")
    assert preview_params(to) == %{}
  end
end
