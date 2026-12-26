defmodule Tymeslot.CalDAVSyncTestFixtures do
  @moduledoc """
  Shared fixtures and stub responders for the CalDAV calendar sync worker
  test files under `test/tymeslot/workers/sync_caldav_calendar_worker/`.

  Provides:
    * canned calendar paths and iCal payloads for two example calendars
    * builders for CalDAV multi-status XML responses (REPORT, sync-collection,
      PROPFIND/ctag)
    * a dual-path stub responder used by tier and force-fetch tests
  """

  import Tymeslot.Factory, only: [insert: 2]

  alias Plug.Conn

  @path1 "/calendars/user/work/"
  @path2 "/calendars/user/personal/"

  @ical_path1 """
  BEGIN:VCALENDAR
  VERSION:2.0
  PRODID:-//Test//Test//EN
  BEGIN:VEVENT
  UID:event-from-path1@test
  DTSTART:20991215T100000Z
  DTEND:20991215T110000Z
  SUMMARY:Path1 Meeting
  END:VEVENT
  END:VCALENDAR
  """

  @ical_path2 """
  BEGIN:VCALENDAR
  VERSION:2.0
  PRODID:-//Test//Test//EN
  BEGIN:VEVENT
  UID:event-from-path2@test
  DTSTART:20991215T140000Z
  DTEND:20991215T150000Z
  SUMMARY:Path2 Meeting
  END:VEVENT
  END:VCALENDAR
  """

  @spec path1() :: String.t()
  def path1, do: @path1

  @spec path2() :: String.t()
  def path2, do: @path2

  @spec ical_path1() :: String.t()
  def ical_path1, do: @ical_path1

  @spec ical_path2() :: String.t()
  def ical_path2, do: @ical_path2

  @doc """
  An iCalendar payload for one event 30 days ahead, inside the sync window.
  """
  @spec future_ical(String.t()) :: String.t()
  def future_ical(uid), do: ical_at(uid, DateTime.add(DateTime.utc_now(), 30, :day))

  @doc "A one-hour event starting at `start_at`, as a server holds it."
  @spec ical_at(String.t(), DateTime.t()) :: String.t()
  def ical_at(uid, start_at) do
    fmt = &Calendar.strftime(&1, "%Y%m%dT%H%M%SZ")

    """
    BEGIN:VCALENDAR
    VERSION:2.0
    PRODID:-//Test//Test//EN
    BEGIN:VEVENT
    UID:#{uid}
    DTSTART:#{fmt.(start_at)}
    DTEND:#{fmt.(DateTime.add(start_at, 3600, :second))}
    SUMMARY:#{uid}
    END:VEVENT
    END:VCALENDAR
    """
  end

  @doc """
  `ical_at/2` repeating by `rule`, with `lines` besides, such as an `EXDATE`.
  """
  @spec series_ical(String.t(), DateTime.t(), String.t(), [String.t()]) :: String.t()
  def series_ical(uid, start_at, rule, lines \\ []) do
    uid
    |> ical_at(start_at)
    |> String.replace("SUMMARY:", Enum.join(["RRULE:#{rule}" | lines], "\n") <> "\nSUMMARY:")
  end

  @doc "The uid the occurrence of the series `uid` at `start_at` is cached under."
  @spec occurrence_uid(String.t(), DateTime.t()) :: String.t()
  def occurrence_uid(uid, start_at),
    do: "#{uid}_#{Calendar.strftime(start_at, "%Y%m%dT%H%M%S")}"

  @doc """
  Caches one event per uid on `path`, last confirmed an hour ago.
  """
  @spec insert_confirmed_events(struct(), String.t(), [String.t()]) :: :ok
  def insert_confirmed_events(integration, path, uids) do
    start_at = DateTime.utc_now() |> DateTime.add(30, :day) |> DateTime.truncate(:microsecond)
    synced = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:microsecond)

    for uid <- uids do
      insert(:provider_calendar_event,
        calendar_integration: integration,
        uid: uid,
        provider: "caldav",
        provider_calendar_id: path,
        provider_event_id: "#{path}#{uid}.ics",
        summary: "Cached #{uid}",
        start_at: start_at,
        end_at: DateTime.add(start_at, 3600, :second),
        all_day: false,
        synced_at: synced
      )
    end

    :ok
  end

  @spec caldav_report_xml(String.t(), String.t()) :: String.t()
  def caldav_report_xml(href, ical_data), do: caldav_report_xml([{href, ical_data}])

  @doc """
  A calendar-query REPORT answer listing each `{href, ical_data}` pair; an
  empty list is a valid listing of an empty calendar.
  """
  @spec caldav_report_xml([{String.t(), String.t()}]) :: String.t()
  def caldav_report_xml(entries) do
    responses =
      Enum.map_join(entries, "\n", fn {href, ical_data} ->
        """
          <D:response>
            <D:href>#{href}</D:href>
            <D:propstat>
              <D:prop>
                <D:getetag>"test-etag"</D:getetag>
                <C:calendar-data>#{String.trim(ical_data)}</C:calendar-data>
              </D:prop>
              <D:status>HTTP/1.1 200 OK</D:status>
            </D:propstat>
          </D:response>
        """
      end)

    """
    <?xml version="1.0" encoding="UTF-8"?>
    <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
    #{responses}
    </D:multistatus>
    """
  end

  @spec sync_collection_xml(String.t(), String.t(), String.t()) :: String.t()
  def sync_collection_xml(href, ical_data, sync_token) do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
      <D:response>
        <D:href>#{href}</D:href>
        <D:propstat>
          <D:prop>
            <D:getetag>"test-etag"</D:getetag>
            <C:calendar-data>#{String.trim(ical_data)}</C:calendar-data>
          </D:prop>
          <D:status>HTTP/1.1 200 OK</D:status>
        </D:propstat>
      </D:response>
      <D:sync-token>#{sync_token}</D:sync-token>
    </D:multistatus>
    """
  end

  @doc """
  A sync-collection response that names a changed resource and its etag but
  withholds the calendar data, as a server is free to do under RFC 6578.
  """
  @spec sync_collection_etag_only_xml(String.t(), String.t()) :: String.t()
  def sync_collection_etag_only_xml(href, sync_token) do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
      <D:response>
        <D:href>#{href}</D:href>
        <D:propstat>
          <D:prop>
            <D:getetag>"test-etag"</D:getetag>
          </D:prop>
          <D:status>HTTP/1.1 200 OK</D:status>
        </D:propstat>
      </D:response>
      <D:sync-token>#{sync_token}</D:sync-token>
    </D:multistatus>
    """
  end

  @spec ctag_xml(String.t()) :: String.t()
  def ctag_xml(ctag) do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <D:multistatus xmlns:D="DAV:" xmlns:CS="http://calendarserver.org/ns/">
      <D:response>
        <D:propstat>
          <D:prop>
            <CS:getctag>#{ctag}</CS:getctag>
          </D:prop>
          <D:status>HTTP/1.1 200 OK</D:status>
        </D:propstat>
      </D:response>
    </D:multistatus>
    """
  end

  @doc """
  A Depth 0 PROPFIND answer carrying a collection's `DAV:sync-token`
  property, as a Tier 1 path with no stored token asks for.
  """
  @spec sync_token_propfind_xml(String.t()) :: String.t()
  def sync_token_propfind_xml(sync_token) do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <D:multistatus xmlns:D="DAV:">
      <D:response>
        <D:propstat>
          <D:prop>
            <D:sync-token>#{sync_token}</D:sync-token>
          </D:prop>
          <D:status>HTTP/1.1 200 OK</D:status>
        </D:propstat>
      </D:response>
    </D:multistatus>
    """
  end

  @doc """
  The body SabreDAV refuses a sync token it no longer knows with, under a 403.
  """
  @spec invalid_sync_token_xml() :: String.t()
  def invalid_sync_token_xml do
    """
    <?xml version="1.0" encoding="utf-8"?>
    <d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns">
      <s:exception>Sabre\\DAV\\Exception\\InvalidSyncToken</s:exception>
      <s:message>Invalid or unknown sync token</s:message>
      <d:valid-sync-token/>
    </d:error>
    """
  end

  @doc """
  Stub responder for tests that configure two calendar paths and expect the
  worker to issue a REPORT against each. Returns a canned 207 Multi-Status
  payload for each known path and 404 for anything else.
  """
  @spec respond_to_dual_paths(Plug.Conn.t()) :: Plug.Conn.t()
  def respond_to_dual_paths(conn) do
    case conn.request_path do
      @path1 ->
        conn
        |> Conn.put_resp_header("content-type", "application/xml")
        |> Conn.send_resp(207, caldav_report_xml("#{@path1}event1.ics", @ical_path1))

      @path2 ->
        conn
        |> Conn.put_resp_header("content-type", "application/xml")
        |> Conn.send_resp(207, caldav_report_xml("#{@path2}event2.ics", @ical_path2))

      other ->
        Conn.send_resp(conn, 404, "unexpected path: #{other}")
    end
  end
end
