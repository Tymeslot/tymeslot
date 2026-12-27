defmodule Tymeslot.Integrations.Calendar.EditedSeriesTest do
  @moduledoc """
  A CalDAV series whose occurrences were edited one by one. Its resource holds
  a `VEVENT` for each edit, and every occurrence is stored with the whole of it,
  so a long-lived stand-up is far larger stored than its calendar is to fetch.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integration
  @moduletag :capture_log

  import Ecto.Query
  import Tymeslot.ExternalCalendarHelpers

  alias Tymeslot.Integrations.Calendar.ICalNormaliser
  alias Tymeslot.Integrations.Calendar.ICalParser
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.Workers.SyncCalDavCalendarWorker

  test "a calendar of several is read" do
    raw =
      for n <- 1..6 do
        document = edited_series("stand-up-#{n}", 100)
        {:ok, raw} = ICalParser.parse(document)
        Enum.map(raw, &Map.merge(&1, %{href: "/cal/#{n}.ics", raw_ical: document}))
      end

    context = %{
      calendar_integration_id: 1,
      provider_calendar_id: "/cal/",
      synced_at: DateTime.utc_now(),
      expansion_range: Sync.window()
    }

    assert {:ok, events} = ICalNormaliser.normalise_events(Enum.concat(raw), context, :caldav)

    by_series = Enum.frequencies_by(events, & &1.provider_event_id)
    assert map_size(by_series) == 6
    assert Enum.all?(by_series, fn {_href, occurrences} -> occurrences > 400 end)
  end

  test "a sync stores every occurrence with its document, a bounded part at a time" do
    host = external_calendar_host(timezone: "Etc/UTC")
    document = edited_series("stand-up", 60)
    integration = connect_calendar(host, :caldav, [document])
    ref = TelemetryCapture.attach([[:tymeslot, :repo, :query]])

    assert :ok =
             perform_job(SyncCalDavCalendarWorker, %{"calendar_integration_id" => integration.id})

    stored =
      Repo.all(
        from e in ProviderCalendarEventSchema,
          where: e.calendar_integration_id == ^integration.id,
          select: {e.summary, fragment("octet_length(?)", e.raw_ical)}
      )

    assert length(stored) > 400
    assert Enum.count(stored, &match?({"Edited stand-up", _size}, &1)) == 60
    assert [_one_size] = Enum.uniq_by(stored, &elem(&1, 1))

    written = written_documents(ref)
    assert Enum.sum(written) > 60_000_000
    assert Enum.max(written) < 40_000_000
  end

  # The bytes of documents in each statement that wrote events.
  defp written_documents(ref, written \\ []) do
    receive do
      {[:tymeslot, :repo, :query], ^ref, _measurements,
       %{source: "provider_calendar_events", query: "INSERT" <> _rest, params: params}} ->
        documents = Enum.filter(params, &match?("BEGIN:VCALENDAR" <> _rest, &1))
        written_documents(ref, [documents |> Enum.map(&byte_size/1) |> Enum.sum() | written])
    after
      0 -> written
    end
  end

  # Every working day since a year ago, the first `edited` of the coming ones
  # changed one by one.
  defp edited_series(uid, edited) do
    today = Date.utc_today()
    first = today |> Date.add(-365) |> Date.beginning_of_week()

    edits =
      today
      |> Stream.iterate(&Date.add(&1, 1))
      |> Stream.filter(&(Date.day_of_week(&1) < 6))
      |> Enum.take(edited)
      |> Enum.map(&vevent(uid, &1, "Edited stand-up", "RECURRENCE-ID:#{stamp(&1)}"))

    master = vevent(uid, first, "Stand-up", "RRULE:FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR")

    Enum.join(["BEGIN:VCALENDAR", "VERSION:2.0", master] ++ edits ++ ["END:VCALENDAR"], "\r\n")
  end

  defp vevent(uid, day, summary, line) do
    Enum.join(
      [
        "BEGIN:VEVENT",
        "UID:#{uid}",
        "DTSTART:#{stamp(day)}",
        "DURATION:PT15M",
        "SUMMARY:#{summary}",
        line,
        "DESCRIPTION:" <> String.duplicate("x", 2_500),
        "END:VEVENT"
      ],
      "\r\n"
    )
  end

  defp stamp(day), do: Date.to_iso8601(day, :basic) <> "T093000Z"
end
