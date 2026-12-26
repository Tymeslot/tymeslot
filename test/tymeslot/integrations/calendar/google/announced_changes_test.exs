defmodule Tymeslot.Integrations.Calendar.Google.AnnouncedChangesTest do
  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :integrations

  alias Tymeslot.Integrations.Calendar.Google.AnnouncedChanges

  @changed "2026-12-24T05:40:00.000Z"

  defp event(overrides) do
    Map.merge(
      %{
        "id" => "evt",
        "updated" => @changed,
        "end" => %{"dateTime" => "2026-12-24T12:00:00+01:00"}
      },
      overrides
    )
  end

  describe "modified_at/1" do
    test "gives the change of a single event that was not over" do
      assert AnnouncedChanges.modified_at([event(%{})]) == [@changed]
    end

    test "leaves out an event that was over when it changed" do
      past = event(%{"end" => %{"dateTime" => "2026-12-08T10:30:00Z"}})

      assert AnnouncedChanges.modified_at([past, event(%{})]) == [@changed]
      assert AnnouncedChanges.modified_at([past]) == []
    end

    test "compares the end in its own offset" do
      # 05:30 UTC, ten minutes before the change.
      over = event(%{"end" => %{"dateTime" => "2026-12-24T06:30:00+01:00"}})
      # 06:30 UTC, fifty minutes after it.
      running = event(%{"end" => %{"dateTime" => "2026-12-24T01:30:00-05:00"}})

      assert AnnouncedChanges.modified_at([over]) == []
      assert AnnouncedChanges.modified_at([running]) == [@changed]
    end

    test "reads the end of an all-day event" do
      assert AnnouncedChanges.modified_at([event(%{"end" => %{"date" => "2026-12-25"}})]) ==
               [@changed]

      assert AnnouncedChanges.modified_at([event(%{"end" => %{"date" => "2026-12-09"}})]) == []
    end

    test "leaves out the occurrences of a series, coming ones included" do
      assert AnnouncedChanges.modified_at([event(%{"recurringEventId" => "series"})]) == []
    end

    test "leaves out an event whose end or change cannot be read" do
      unreadable = [
        Map.delete(event(%{}), "end"),
        Map.delete(event(%{}), "updated"),
        event(%{"end" => nil}),
        event(%{"end" => %{"date" => "soon"}}),
        event(%{"end" => %{"dateTime" => nil}}),
        event(%{"updated" => "yesterday"})
      ]

      assert AnnouncedChanges.modified_at(unreadable) == []
    end
  end
end
