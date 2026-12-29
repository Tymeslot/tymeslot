defmodule TymeslotWeb.Dashboard.Polls.AvailabilityWeekTest do
  @moduledoc """
  What the week grid draws for a given moment. Picking times from it is in
  `PollsTest`, moving through it by keyboard in `PollWeekGridTest`.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias TymeslotWeb.Dashboard.Polls.AvailabilityWeek

  @moduletag :polls

  @cells "button[data-at]"

  test "is one tab stop, on the first time that can still be picked" do
    # A week of half hours from 08:00 to 20:00, none of them past.
    assert {168, ["2030-05-06T08:00"]} = tab_stops(~U[2030-05-06 05:00:00Z])

    # From 08:00 today's early times are past, so the row's next day has it.
    assert {168, ["2030-05-07T08:00"]} = tab_stops(~U[2030-05-06 12:10:00Z])
  end

  defp tab_stops(now) do
    grid =
      (&AvailabilityWeek.grid/1)
      |> render_component(
        id: "week",
        first_day: ~D[2030-05-06],
        timezone: "Etc/UTC",
        slots: [],
        now: now,
        myself: nil
      )
      |> LazyHTML.from_fragment()

    {grid |> LazyHTML.query(@cells <> "[tabindex]") |> Enum.count(),
     grid |> LazyHTML.query(@cells <> "[tabindex='0']") |> LazyHTML.attribute("data-at")}
  end
end
