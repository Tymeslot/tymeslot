defmodule Tymeslot.Integrations.Calendar.CalDAV.OfflineQueueMissingEventTest do
  @moduledoc """
  A queued change whose event the server no longer has: whether the replay
  writes it anew depends on the meeting behind the row, and never on what the
  row holds of the server's copy.

  A row queued before any sync read its event holds neither ETag nor document,
  one Tymeslot has written and no sync has read since holds the ETag alone, and one a sync has read
  holds both. `CalDAVServer` keeps every write to its precondition, so a
  conditional write to a missing event is refused as a real server refuses it.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :integrations

  import Mox

  alias Tymeslot.CalDAVServer
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Calendar.CalDAV.OfflineQueue
  alias Tymeslot.Integrations.Calendar.CalDAV.QueueQueries
  alias Tymeslot.Repo
  alias Tymeslot.Test.CalDAVAccountStub

  setup :verify_on_exit!

  @work "/calendars/host/work/"
  @projects "/calendars/host/projects/"
  @href @work <> "queued-uid.ics"

  @client %{
    base_url: "https://caldav.example.com",
    username: "user",
    password: "pass",
    calendar_paths: [@work],
    provider: :caldav
  }

  @document Enum.join(
              [
                "BEGIN:VCALENDAR",
                "VERSION:2.0",
                "BEGIN:VEVENT",
                "UID:queued-uid",
                "DTSTAMP:20260101T090000Z",
                "DTSTART:20300101T100000Z",
                "DTEND:20300101T110000Z",
                "SUMMARY:As last synced",
                "END:VEVENT",
                "END:VCALENDAR",
                ""
              ],
              "\r\n"
            )

  setup do
    server = CalDAVServer.start(%{})
    serve(server)

    integration =
      insert(:calendar_integration,
        provider: "caldav",
        base_url: "https://caldav.example.com",
        calendar_paths: [@work],
        calendar_list: [
          %{id: @work, path: @work, name: "Work", selected: true, primary: true},
          %{id: @projects, path: @projects, name: "Projects", selected: false}
        ]
      )

    start_time = DateTime.add(DateTime.utc_now(:second), 2, :day)

    %{
      server: server,
      integration: integration,
      times: %{start_time: start_time, end_time: DateTime.add(start_time, 1, :hour)}
    }
  end

  for {shape, held} <- [
        {"never read by a sync", %{etag: nil, raw_ical: nil, provider_event_id: nil}},
        {"holding an ETag and no document",
         %{etag: ~s("cached"), raw_ical: nil, provider_event_id: @href}},
        {"holding an ETag and the document",
         %{etag: ~s("cached"), raw_ical: @document, provider_event_id: @href}}
      ] do
    describe "a changed row #{shape}, its event gone" do
      @describetag held: held

      test "has its event written anew when a live meeting claims it", ctx do
        row = insert_row(ctx)
        insert_meeting(ctx, row, status: :confirmed)

        assert :ok = OfflineQueue.flush(ctx.integration, @client)

        assert CalDAVServer.hrefs(ctx.server) == [@href]
        assert CalDAVServer.document(ctx.server, @href) =~ "SUMMARY:Queued"
        assert %{sync_state: "synced", sync_attempts: 0, sync_last_error: nil} = Repo.reload!(row)
      end

      test "stays deleted when no meeting claims it, whatever the ownership flag says", ctx do
        row = insert_row(ctx)

        assert :ok = OfflineQueue.flush(ctx.integration, @client)

        assert CalDAVServer.hrefs(ctx.server) == []
        assert_recorded_missing(row)
      end

      test "stays deleted when its meeting is cancelled", ctx do
        row = insert_row(ctx)
        insert_meeting(ctx, row, status: :cancelled)

        assert :ok = OfflineQueue.flush(ctx.integration, @client)

        assert CalDAVServer.hrefs(ctx.server) == []
        assert_recorded_missing(row)
      end

      test "stays deleted when it is over, and the row is dropped", ctx do
        start_time = DateTime.add(DateTime.utc_now(:second), -2, :day)

        ctx = %{
          ctx
          | times: %{start_time: start_time, end_time: DateTime.add(start_time, 1, :hour)}
        }

        row = insert_row(ctx)
        insert_meeting(ctx, row, status: :confirmed)

        assert :ok = OfflineQueue.flush(ctx.integration, @client)

        assert CalDAVServer.hrefs(ctx.server) == []
        assert Repo.reload(row) == nil
        assert QueueQueries.list_pending(ctx.integration.id, 100, 100) == []
      end

      test "is changed where the host moved it, with no second event", ctx do
        row = insert_row(ctx)
        insert_meeting(ctx, row, status: :confirmed)
        CalDAVServer.store(ctx.server, @projects <> "moved.ics", @document)

        assert :ok = OfflineQueue.flush(ctx.integration, @client)

        assert CalDAVServer.hrefs(ctx.server) == [@projects <> "moved.ics"]
        assert CalDAVServer.document(ctx.server, @projects <> "moved.ics") =~ "SUMMARY:Queued"
        assert Repo.reload!(row).sync_state == "synced"
      end

      test "keeps the row queued when writing it anew fails", ctx do
        row = insert_row(ctx)
        insert_meeting(ctx, row, status: :confirmed)

        # Refused as a write to a missing event is, until the create.
        stub(HTTPClientMock, :put, fn _url, _body, headers, _opts ->
          create? = List.keymember?(headers, "If-None-Match", 0)
          {:ok, %Req.Response{status: if(create?, do: 502, else: 412), body: ""}}
        end)

        assert :ok = OfflineQueue.flush(ctx.integration, @client)

        reloaded = Repo.reload!(row)
        assert reloaded.sync_state == "locally_modified"
        assert reloaded.sync_attempts == 0

        assert reloaded.sync_last_error ==
                 "The calendar server reported an error. Tymeslot will retry automatically."
      end
    end
  end

  # The flag is set throughout, as `QueueWiring.tag/3` sets it on a queued
  # booking: it is on events the organiser created in the grid as well.
  defp insert_row(ctx) do
    insert(
      :provider_calendar_event,
      Map.merge(ctx.held, %{
        calendar_integration: ctx.integration,
        uid: "queued-uid",
        provider: "caldav",
        provider_calendar_id: @work,
        summary: "Queued",
        start_at: microseconds(ctx.times.start_time),
        end_at: microseconds(ctx.times.end_time),
        all_day: false,
        timezone: "UTC",
        created_by_tymeslot: true,
        sync_state: "locally_modified"
      })
    )
  end

  defp microseconds(time), do: %{time | microsecond: {0, 6}}

  defp insert_meeting(ctx, row, attrs) do
    insert(
      :meeting,
      [
        calendar_integration_id: ctx.integration.id,
        calendar_uid: row.uid,
        start_time: ctx.times.start_time,
        end_time: ctx.times.end_time
      ] ++ attrs
    )
  end

  defp assert_recorded_missing(row) do
    reloaded = Repo.reload!(row)
    assert reloaded.sync_state == "locally_modified"
    assert reloaded.sync_attempts == 1
    assert reloaded.sync_last_error == "The event no longer exists on the calendar server."
  end

  # The search of the account's calendars for the event.
  defp serve(server) do
    stub(HTTPClientMock, :request, fn method, url, body, _headers, _opts ->
      CalDAVAccountStub.answer(
        %{calendars: [@work, @projects], resources: CalDAVServer.by_collection(server)},
        method,
        url,
        body
      )
    end)
  end
end
