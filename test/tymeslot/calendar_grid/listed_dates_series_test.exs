defmodule Tymeslot.CalendarGrid.ListedDatesSeriesTest do
  @moduledoc """
  A CalDAV event that repeats on the dates it lists (`RDATE`), without a repeat
  rule, changed from the calendar: from its document, through the sync's rows,
  to the request the server receives. The event is one resource, so one of its
  dates is changed by rewriting it, never by writing or deleting it whole.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.CalendarGrid.Changes
  alias Tymeslot.CalendarGrid.EventPayload
  alias Tymeslot.Integrations.Calendar.ICalBuilder.LineFolder
  alias Tymeslot.Integrations.Calendar.ICalNormaliser
  alias Tymeslot.Integrations.Calendar.ICalParser
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Integrations.Calendar.Sync

  setup :verify_on_exit!

  @document """
  BEGIN:VCALENDAR\r
  VERSION:2.0\r
  PRODID:-//Example Corp//Calendar 1.0//EN\r
  BEGIN:VEVENT\r
  UID:shift\r
  DTSTAMP:20260901T090000Z\r
  DTSTART;TZID=Europe/Berlin:20260908T090000\r
  DTEND;TZID=Europe/Berlin:20260908T120000\r
  RDATE;TZID=Europe/Berlin:20260910T090000,20260917T140000\r
  SUMMARY:Shift\r
  END:VEVENT\r
  END:VCALENDAR\r
  """

  setup do
    with_scoped_config(:tymeslot, :calendar_module, Operations)
    user = insert(:user)

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "caldav",
        base_url: "https://caldav.example.com",
        calendar_paths: ["/cal/"]
      )

    {:ok, [raw]} = ICalParser.parse(@document)
    raw = Map.merge(raw, %{href: "/cal/shift.ics", etag: "\"etag-1\"", raw_ical: @document})

    context = %{
      calendar_integration_id: integration.id,
      provider_calendar_id: "/cal/",
      synced_at: ~U[2026-09-01 00:00:00Z],
      expansion_range: {~U[2026-09-01 00:00:00Z], ~U[2026-10-01 00:00:00Z]}
    }

    {:ok, events} = ICalNormaliser.normalise_events([raw], context, :caldav)
    {:ok, _count} = Sync.upsert_cache(integration, events)

    %{user: user, integration: integration}
  end

  defp row(integration, key) do
    {:ok, row} = ProviderCalendarEventQueries.get_by_uid(integration.id, "shift_#{key}")
    row
  end

  defp expect_put do
    test_pid = self()

    expect(Tymeslot.HTTPClientMock, :put, fn _url, body, _headers, _opts ->
      send(test_pid, {:put, LineFolder.unfold_lines(body)})
      {:ok, %Req.Response{status: 204, body: "", headers: %{}}}
    end)
  end

  test "each date shows as part of a series", %{integration: integration} do
    for key <- ["20260908T090000", "20260910T090000", "20260917T140000"] do
      row = row(integration, key)
      assert EventPayload.recurring?(row)
      assert Changes.edit_scopes(row) == {:ok, :series}
    end
  end

  test "deleting one date excludes it and keeps the others", %{
    user: user,
    integration: integration
  } do
    expect_put()
    deleted = row(integration, "20260917T140000")

    assert {:ok, _deleted} = Changes.delete_event(user.id, deleted, :occurrence)

    assert_received {:put, lines}
    assert "EXDATE;TZID=Europe/Berlin:20260917T140000" in lines
    assert "RDATE;TZID=Europe/Berlin:20260910T090000,20260917T140000" in lines
    assert "DTSTART;TZID=Europe/Berlin:20260908T090000" in lines

    assert {:error, :not_found} =
             ProviderCalendarEventQueries.get_by_uid(integration.id, deleted.uid)

    assert row(integration, "20260910T090000")
  end

  test "an edit of one date is written for that date alone", %{
    user: user,
    integration: integration
  } do
    expect_put()

    assert {:ok, _updated} =
             Changes.update_event(
               user.id,
               row(integration, "20260910T090000"),
               %{summary: "Late shift"},
               recurrence_scope: :this_only
             )

    assert_received {:put, lines}
    assert "RECURRENCE-ID;TZID=Europe/Berlin:20260910T090000" in lines
    assert "SUMMARY:Late shift" in lines
    assert "SUMMARY:Shift" in lines
  end

  test "a move of every date moves the listed ones along", %{
    user: user,
    integration: integration
  } do
    expect_put()
    row = row(integration, "20260910T090000")

    assert {:ok, _updated} =
             Changes.update_event(
               user.id,
               row,
               %{
                 start_at: DateTime.add(row.start_at, 1, :hour),
                 end_at: DateTime.add(row.end_at, 1, :hour)
               },
               recurrence_scope: :all
             )

    assert_received {:put, lines}
    assert "DTSTART;TZID=Europe/Berlin:20260908T100000" in lines
    assert "RDATE;TZID=Europe/Berlin:20260910T100000,20260917T150000" in lines
  end

  test "a change of one date and those after it is refused, and nothing is written", %{
    user: user,
    integration: integration
  } do
    assert {:error, %{reason: :not_recurring, retry: :not_queued}} =
             Changes.update_event(
               user.id,
               row(integration, "20260910T090000"),
               %{summary: "Late shift"},
               recurrence_scope: :following
             )

    assert row(integration, "20260910T090000").summary == "Shift"
  end
end
