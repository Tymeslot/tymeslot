defmodule TymeslotWeb.Live.Themes.NothingFreeNoticeTest do
  @moduledoc """
  Quill and Rhythm on a schedule step with no free day on show: the slot
  panel says so in place of its prompt to pick a day, which no day on show
  would answer. Quill pages by month, Rhythm by week, so each names its own
  period. An organiser with no weekly hours has no free day anywhere, which
  is also where the landing search gives up and leaves the booker.
  """
  use TymeslotWeb.LiveCase, async: false

  @moduletag :themes
  @moduletag :scheduling

  import Mox
  import Tymeslot.JourneyFixtureHelpers

  alias Tymeslot.CalendarMock
  alias Tymeslot.Infrastructure.AvailabilityCache
  alias Tymeslot.TestMocks

  @notice "#schedule-step [data-testid='slot-list-nothing-free']"
  @prompt "Please select a date to see available times"

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    AvailabilityCache.clear_all()
    TestMocks.setup_all_mocks()

    CalendarMock
    |> stub(:get_events_for_range_fresh, fn _user_id, _start, _end -> {:ok, []} end)
    |> stub(:get_booking_integration_info, fn _user_id -> {:error, :no_integration} end)

    :ok
  end

  for {theme, theme_id, line} <- [
        {"Quill", "1", "No times available this month"},
        {"Rhythm", "2", "No times available this week"}
      ] do
    describe theme do
      test "says no time is free, and asks for no day, when none on show is",
           %{conn: conn} do
        %{profile: profile} =
          seed_organiser(unquote(theme_id), "#{unquote(theme_id)}-none-free", days: [])

        {:ok, view, _html} = live(conn, "/#{profile.username}/quick-chat")
        await_availability(view)

        assert has_element?(view, @notice, unquote(line))
        assert has_element?(view, "#schedule-step [role='status']", unquote(line))
        refute render(view) =~ @prompt
      end

      test "claims nothing while a day is free", %{conn: conn} do
        %{profile: profile} = seed_organiser(unquote(theme_id), "#{unquote(theme_id)}-free")

        {:ok, view, _html} = live(conn, "/#{profile.username}/quick-chat")
        await_availability(view)

        refute has_element?(view, @notice)
        refute render(view) =~ unquote(line)
      end
    end
  end
end
