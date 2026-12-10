defmodule TymeslotWeb.Live.Themes.CustomizationLoadTest do
  @moduledoc """
  A booking page reads the organiser's theme customisation once per mount:
  once on the static render and once on the connected mount, never again from
  the theme's own mount or `handle_params`.
  """
  use TymeslotWeb.ConnCase, async: true

  @moduletag :themes
  @moduletag :live

  import Phoenix.LiveViewTest
  import Tymeslot.Factory

  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.TestMocks
  alias TymeslotWeb.ThemeTestMatrix

  setup tags do
    Mox.set_mox_from_context(tags)
    TestMocks.setup_calendar_mocks()

    user = insert(:user)
    profile = insert(:profile, user: user, username: "load-once")
    insert(:calendar_integration, user: user, is_active: true)
    insert(:meeting_type, user: user, name: "Quick Chat", duration_minutes: 30)

    ref = TelemetryCapture.attach([[:tymeslot, :repo, :query]])

    %{profile: profile, ref: ref}
  end

  for theme_id <- ThemeTestMatrix.ids() do
    test "theme #{theme_id}: the booking page reads the customisation once per mount",
         %{conn: conn, profile: profile, ref: ref} do
      {:ok, _view, _html} = live(conn, "/#{profile.username}?theme=#{unquote(theme_id)}")

      assert reads(ref) == 2
    end
  end

  defp reads(ref, count \\ 0) do
    receive do
      {[:tymeslot, :repo, :query], ^ref, _measurements, %{source: "theme_customizations"}} ->
        reads(ref, count + 1)

      {[:tymeslot, :repo, :query], ^ref, _measurements, _metadata} ->
        reads(ref, count)
    after
      0 -> count
    end
  end
end
