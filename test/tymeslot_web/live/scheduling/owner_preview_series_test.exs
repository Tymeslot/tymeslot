defmodule TymeslotWeb.Live.Scheduling.OwnerPreviewSeriesTest do
  @moduledoc """
  An owner previewing a meeting type that offers a series: the simulated
  confirmation lists the sessions a visitor's booking of the same time lists,
  on every registered theme, with nothing stored and no manage links to pages
  that do not exist.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :bookings
  @moduletag :live

  import TymeslotWeb.SeriesBookingHelpers

  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.Live.Scheduling.PreviewToken
  alias TymeslotWeb.ThemeTestMatrix

  setup :setup_series

  for theme <- ThemeTestMatrix.registered() do
    @tag :capture_log
    test "#{theme.name}: a preview confirms the sessions a real booking confirms", %{conn: conn} do
      %{user: user, profile: profile} =
        organiser(
          unquote(theme.id),
          "preview-series-#{unquote(theme.slug)}",
          Keyword.put(weekly(), :series_required, false)
        )

      preview = book(conn, profile, preview: true, preview_token: PreviewToken.sign(user.id))
      preview_sessions = session_times(preview)
      refute has_element?(preview, "[data-testid='series-manage']")
      refute has_element?(preview, ".series-list__link")
      assert meetings(user) == []

      real = book(conn, profile, [])
      stored = meetings(user)
      assert preview_sessions == session_times(real)

      # A test-only theme without a series moment books the one session picked.
      if unquote(theme.fixture) and length(stored) == 1,
        do: assert(preview_sessions == []),
        else: assert(length(preview_sessions) == 4)
    end
  end

  defp book(conn, profile, params) do
    query = URI.encode_query([timezone: "Etc/UTC"] ++ params)
    {:ok, view, _html} = live(conn, "/#{profile.username}?#{query}")
    BookingDriver.book(view, attendee: %{name: "Ada", email: "ada@example.com"})
    view
  end

  defp session_times(view) do
    view
    |> render()
    |> booked_sessions()
    |> Enum.map(&(&1 |> Floki.find(".series-list__when") |> Floki.text() |> String.trim()))
  end
end
