defmodule Tymeslot.Workers.SyncCalDavCalendarWorker.SeriesChangesTest do
  @moduledoc """
  What the cache holds of a CalDAV series after its owner changed it in their
  own calendar, on a server that reports changes by sync token.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :workers
  @moduletag :calendar
  @moduletag :integration

  import Tymeslot.CalDAVMissingBookingHelpers
  import Tymeslot.CalDAVSyncTestFixtures
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Integrations.Calendar.CalDAV.SyncReconciler
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema

  @series "standup@test"
  @href "/calendars/user/work/standup.ics"
  @weekly "FREQ=WEEKLY;COUNT=4"

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})

    integration = integration(1)
    start = DateTime.utc_now() |> DateTime.add(7, :day) |> DateTime.truncate(:second)
    dates = for week <- 0..3, do: DateTime.add(start, week * 7, :day)

    report(integration, series_ical(@series, start, @weekly))
    assert series_uids(integration) == occurrences(dates)

    %{integration: integration, start: start, dates: dates}
  end

  test "a deleted occurrence leaves the calendar with the sync that reports it", ctx do
    [first, second, third, fourth] = ctx.dates
    exdate = "EXDATE:#{Calendar.strftime(second, "%Y%m%dT%H%M%SZ")}"

    report(ctx.integration, series_ical(@series, ctx.start, @weekly, [exdate]))

    assert series_uids(ctx.integration) == occurrences([first, third, fourth])
    assert shown_starts(ctx.integration, second) == []
    assert "stays-#{path1()}" in cached_uids(ctx.integration)
  end

  test "a series moved to another hour is shown at the new one alone", ctx do
    moved = Enum.map(ctx.dates, &DateTime.add(&1, 3, :hour))

    report(ctx.integration, series_ical(@series, hd(moved), @weekly))

    assert series_uids(ctx.integration) == occurrences(moved)
  end

  test "a series ended before any date that is read leaves the calendar", ctx do
    long_ago = DateTime.add(ctx.start, -1000, :day)

    report(ctx.integration, series_ical(@series, long_ago, "FREQ=WEEKLY;COUNT=2"))

    assert series_uids(ctx.integration) == []
  end

  test "an occurrence with a change waiting for the server is kept", ctx do
    [_first, second | _rest] = ctx.dates
    queued = occurrence_uid(@series, second)

    Repo.update_all(from(e in ProviderCalendarEventSchema, where: e.uid == ^queued),
      set: [sync_state: "locally_modified"]
    )

    # Reported again as it now is, which includes the queue's own request.
    serve_change(series_ical(@series, DateTime.add(ctx.start, 3, :hour), @weekly))
    sync(ctx.integration)

    assert queued in series_uids(ctx.integration)
    refute occurrence_uid(@series, ctx.start) in series_uids(ctx.integration)
  end

  test "nothing goes while a part of the series cannot be read", ctx do
    [first | _rest] = ctx.dates

    unreadable = """
    BEGIN:VEVENT
    UID:#{@series}
    DTSTART:garbage
    RRULE:#{@weekly}
    SUMMARY:Standup
    END:VEVENT
    """

    override =
      String.replace(
        ical_at(@series, first),
        "SUMMARY:",
        "RECURRENCE-ID:#{Calendar.strftime(first, "%Y%m%dT%H%M%SZ")}\nSUMMARY:"
      )

    report(
      ctx.integration,
      String.replace(override, "END:VCALENDAR", unreadable <> "END:VCALENDAR")
    )

    assert series_uids(ctx.integration) == occurrences(ctx.dates)
  end

  test "an occurrence written after the server was asked is kept", ctx do
    read_at = DateTime.add(DateTime.utc_now(:microsecond), -60, :second)

    assert :ok = SyncReconciler.process_tier1(ctx.integration, [one_off()], [], read_at: read_at)
    assert occurrence_uid(@series, ctx.start) in series_uids(ctx.integration)

    assert :ok = SyncReconciler.process_tier1(ctx.integration, [one_off()], [])
    assert series_uids(ctx.integration) == [@series]
  end

  # The series, made into a single event again.
  defp one_off do
    start = DateTime.utc_now() |> DateTime.add(3, :day) |> DateTime.truncate(:second)

    %{
      uid: @series,
      summary: "Standup",
      start_time: start,
      end_time: DateTime.add(start, 1, :hour),
      href: @href
    }
  end

  defp report(integration, ical) do
    serve_change(ical)
    assert :ok = sync(integration)
  end

  defp serve_change(ical) do
    serve(%{
      resources: %{path1() => [{@href, ical}]},
      deltas: %{path1() => %{changed: [{@href, ical}]}}
    })
  end

  defp series_uids(integration),
    do: integration |> cached_uids() |> Enum.filter(&String.starts_with?(&1, @series))

  defp occurrences(dates), do: Enum.map(dates, &occurrence_uid(@series, &1))

  defp shown_starts(integration, start) do
    [integration.id]
    |> ProviderCalendarEventQueries.list_for_range(start, DateTime.add(start, 1, :hour))
    |> Enum.map(& &1.start_at)
  end
end
