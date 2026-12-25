defmodule Tymeslot.Integrations.Calendar.ICalBuilder.SeriesCustomZoneTest do
  @moduledoc """
  Editing a series whose `TZID` only its own document defines.

  Its occurrences are known as instants and none can be named on the series'
  clock, so an edit that has to name one is refused rather than written an hour
  or a day off, where it would match no occurrence at all.
  """
  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :integrations
  @moduletag :unit

  import Mox
  import Tymeslot.Test.ICalSeriesFixtures

  alias Tymeslot.Integrations.Calendar.CalDAV.Client
  alias Tymeslot.Integrations.Calendar.CalDAV.Events
  alias Tymeslot.Integrations.Calendar.CalDAV.SeriesTiming
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Series

  setup :verify_on_exit!

  # The second occurrence as its row has it, in UTC: 10:00 on its own clock.
  @key "20260511T080000"

  @moved %{start_time: ~U[2026-05-11 09:00:00Z], end_time: ~U[2026-05-11 09:30:00Z]}

  defp document do
    calendar(custom_vtimezone() <> master("DTSTART;TZID=Customized Time Zone:20260504T100000"))
  end

  defp only_an_override do
    calendar(
      custom_vtimezone() <>
        """
        BEGIN:VEVENT
        UID:weekly-sync@example.com
        RECURRENCE-ID;TZID=Customized Time Zone:20260511T100000
        DTSTART;TZID=Customized Time Zone:20260511T150000
        DURATION:PT30M
        END:VEVENT
        """
    )
  end

  test "no occurrence of it is cancelled, edited or split off" do
    refused = {:error, :unknown_timezone}

    assert Series.exclude_occurrence(document(), @key, "Etc/UTC") == refused
    assert Series.put_override(document(), @key, %{summary: "Renamed"}, "Etc/UTC") == refused
    assert Series.put_override(document(), @key, @moved, "Etc/UTC") == refused
    assert Series.split(document(), @key, %{summary: "Renamed"}, "Etc/UTC") == refused
    assert Series.truncate(document(), @key, "Etc/UTC") == refused
  end

  test "nor is one of a resource that holds only changed occurrences" do
    refused = {:error, :unknown_timezone}

    assert Series.exclude_occurrence(only_an_override(), "20260511T100000", "Etc/UTC") == refused

    assert Series.put_override(only_an_override(), "20260511T100000", @moved, "Etc/UTC") ==
             refused
  end

  test "every occurrence at once takes a new title, but no new time or rule" do
    assert {:ok, renamed} =
             Series.edit_master(document(), @key, %{summary: "Renamed"}, "Etc/UTC")

    assert "SUMMARY:Renamed" in lines(renamed)
    assert "DTSTART;TZID=Customized Time Zone:20260504T100000" in lines(renamed)

    for changes <- [@moved, %{recurrence_rule: "FREQ=WEEKLY;UNTIL=20261231"}] do
      assert Series.edit_master(document(), @key, changes, "Etc/UTC") ==
               {:error, :unknown_timezone}
    end
  end

  test "a series that has ended is not said to end before a slot nobody can place" do
    ended =
      String.replace(
        document(),
        "RRULE:FREQ=WEEKLY",
        "RRULE:FREQ=WEEKLY;UNTIL=20260511T080000Z"
      )

    refute SeriesTiming.ends_before?(ended, "20260511T083000", "Etc/UTC")
  end

  test "nothing is sent to the server for a refused edit" do
    client = %Client{
      base_url: "https://caldav.example.com",
      username: "user",
      password: "pass",
      calendar_paths: ["/cal/"],
      provider: :caldav
    }

    occurrence = %{
      href: "/cal/weekly-sync.ics",
      key: @key,
      timezone: "Etc/UTC",
      document: document(),
      etag: "\"etag-1\"",
      changes: @moved
    }

    for write <- [
          &Events.delete_occurrence/4,
          &Events.update_occurrence/4,
          &Events.update_series/4,
          &Events.split_series/4
        ] do
      assert write.(client, "/cal/", occurrence, skip_breaker: true) ==
               {:error, :unknown_timezone}
    end
  end
end
