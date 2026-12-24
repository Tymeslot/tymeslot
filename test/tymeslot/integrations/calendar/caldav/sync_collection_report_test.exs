defmodule Tymeslot.Integrations.Calendar.CalDAV.SyncCollectionReportTest do
  @moduledoc """
  Tests for `Tymeslot.Integrations.Calendar.CalDAV.SyncCollectionReport`.

  The network round-trip is already covered by `CalDAV.Http` tests; this
  module focuses on the pure building/parsing logic:

    * `build_report/1` produces a delta body that embeds (and properly
      escapes) the stored token.
    * `parse_response/2` splits 207 Multi-Status responses into changed
      events and the hrefs the server reported as removed, surfaces the new
      sync token, and names the resources whose event data the server withheld
      rather than mistaking them for a batch of deletions.
    * `parse_ctag_response/1` extracts the CTag or returns `nil` when
      the server omits it.

  Escaping the sync token now belongs to `Calendar.Utils.XmlEscape`, and is
  covered by that module's own test.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  @moduletag :calendar

  alias Tymeslot.Integrations.Calendar.CalDAV.SyncCollectionReport

  @calendar_url "https://example.com/calendars/alice/cal/"

  describe "build_report/1" do
    test "binary token embeds the token value" do
      body = SyncCollectionReport.build_report("https://example.com/sync/token-42")

      assert body =~ "<d:sync-collection"
      assert body =~ "<d:sync-token>https://example.com/sync/token-42</d:sync-token>"
      assert body =~ "<d:sync-level>1</d:sync-level>"
    end

    test "a token containing XML special characters is escaped" do
      body = SyncCollectionReport.build_report(~s(a&b<c>"d'))

      assert body =~ "<d:sync-token>a&amp;b&lt;c&gt;&quot;d&apos;</d:sync-token>"
      refute body =~ "a&b<c>"
    end
  end

  describe "parse_response/2 — a resource holding more than one VEVENT" do
    defp series_response do
      ical = """
      BEGIN:VCALENDAR
      VERSION:2.0
      BEGIN:VEVENT
      UID:standup@example.com
      DTSTART:20261005T090000Z
      DTEND:20261005T093000Z
      RRULE:FREQ=WEEKLY;COUNT=3
      SUMMARY:Weekly standup
      END:VEVENT
      BEGIN:VEVENT
      UID:standup@example.com
      RECURRENCE-ID:20261012T090000Z
      DTSTART:20261012T140000Z
      DTEND:20261012T143000Z
      SUMMARY:Weekly standup (moved)
      END:VEVENT
      END:VCALENDAR
      """

      body = """
      <?xml version="1.0" encoding="utf-8"?>
      <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
        <d:response>
          <d:href>/calendars/alice/cal/standup.ics</d:href>
          <d:propstat>
            <d:prop>
              <d:getetag>"etag-standup"</d:getetag>
              <c:calendar-data>#{ical}</c:calendar-data>
            </d:prop>
            <d:status>HTTP/1.1 200 OK</d:status>
          </d:propstat>
        </d:response>
        <d:sync-token>https://example.com/sync/new-token</d:sync-token>
      </d:multistatus>
      """

      body
    end

    # The incremental sync dropped everything after the first VEVENT, exactly
    # as the full fetch did, so a changed series arrived as one event.
    test "returns every VEVENT of a changed resource" do
      body = series_response()

      assert {:ok, {[master, override], [], _token}} =
               SyncCollectionReport.parse_response(body, @calendar_url)

      assert master.recurrence_id == nil
      assert override.recurrence_id == "20261012T090000Z"

      # Both name the resource they came from.
      assert master.href == "/calendars/alice/cal/standup.ics"
      assert override.href == "/calendars/alice/cal/standup.ics"
      assert override.etag == "etag-standup"
    end

    # Every VEVENT carries the resource it came from, as the full fetch does.
    # Without it the cached row lost its document on each incremental sync,
    # and a grid edit could no longer patch the event in place.
    test "carries the whole resource document on every VEVENT" do
      assert {:ok, {[master, override], [], _token}} =
               SyncCollectionReport.parse_response(series_response(), @calendar_url)

      assert master.raw_ical =~ "RRULE:FREQ=WEEKLY;COUNT=3"
      assert master.raw_ical =~ "RECURRENCE-ID:20261012T090000Z"
      assert override.raw_ical == master.raw_ical
    end
  end

  describe "parse_response/2" do
    test "separates changed events from deleted hrefs and extracts the new sync token" do
      ical = """
      BEGIN:VCALENDAR
      VERSION:2.0
      BEGIN:VEVENT
      UID:event-1@example.com
      SUMMARY:Team Sync
      DTSTART:20260401T100000Z
      DTEND:20260401T110000Z
      END:VEVENT
      END:VCALENDAR
      """

      body = """
      <?xml version="1.0" encoding="utf-8"?>
      <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
        <d:response>
          <d:href>/calendars/alice/cal/event-1.ics</d:href>
          <d:propstat>
            <d:prop>
              <d:getetag>"etag-1"</d:getetag>
              <c:calendar-data>#{ical}</c:calendar-data>
            </d:prop>
            <d:status>HTTP/1.1 200 OK</d:status>
          </d:propstat>
        </d:response>
        <d:response>
          <d:href>/calendars/alice/cal/deleted.ics</d:href>
          <d:status>HTTP/1.1 404 Not Found</d:status>
        </d:response>
        <d:sync-token>https://example.com/sync/new-token</d:sync-token>
      </d:multistatus>
      """

      assert {:ok, {events, deleted, sync_token}} =
               SyncCollectionReport.parse_response(body, @calendar_url)

      assert [event] = events
      assert event.href == "/calendars/alice/cal/event-1.ics"
      assert event.etag == "etag-1"
      assert event.summary == "Team Sync"

      assert deleted == ["/calendars/alice/cal/deleted.ics"]
      assert sync_token == "https://example.com/sync/new-token"
    end

    test "returns nil sync token when the server omits it" do
      body = """
      <?xml version="1.0" encoding="utf-8"?>
      <d:multistatus xmlns:d="DAV:">
      </d:multistatus>
      """

      assert {:ok, {[], [], nil}} = SyncCollectionReport.parse_response(body, @calendar_url)
    end

    test "returns {:error, :invalid_response} for malformed XML" do
      assert {:error, :invalid_response} =
               SyncCollectionReport.parse_response("not xml at all", @calendar_url)
    end

    # Every `response` element is matched and then searched again for its
    # properties, so a response nested hundreds of thousands deep inside
    # itself would take quadratic time if it were ever parsed.
    test "refuses a response nested past the depth limit, quickly" do
      depth = 200_000

      body =
        ~s(<?xml version="1.0" encoding="utf-8"?><d:multistatus xmlns:d="DAV:">) <>
          String.duplicate("<d:response>", depth) <>
          "<d:href>/cal/a.ics</d:href>" <>
          String.duplicate("</d:response>", depth) <> "</d:multistatus>"

      log =
        capture_log(fn ->
          {microseconds, result} =
            :timer.tc(fn -> SyncCollectionReport.parse_response(body, @calendar_url) end)

          assert result == {:error, :invalid_response}
          assert microseconds < 5_000_000
        end)

      refute log =~ "/cal/a.ics"
    end

    test "a changed resource returned without its calendar data is never read as deleted" do
      body = """
      <?xml version="1.0" encoding="utf-8"?>
      <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
        <d:response>
          <d:href>/calendars/alice/cal/event-1.ics</d:href>
          <d:propstat>
            <d:prop>
              <d:getetag>"etag-1"</d:getetag>
            </d:prop>
            <d:status>HTTP/1.1 200 OK</d:status>
          </d:propstat>
        </d:response>
        <d:sync-token>https://example.com/sync/new-token</d:sync-token>
      </d:multistatus>
      """

      assert {:withheld, ["/calendars/alice/cal/event-1.ics"],
              {[], [], "https://example.com/sync/new-token"}} =
               SyncCollectionReport.parse_response(body, @calendar_url)
    end

    test "calendar data reported in its own 404 propstat is not a deletion" do
      body = """
      <?xml version="1.0" encoding="utf-8"?>
      <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
        <d:response>
          <d:href>/calendars/alice/cal/event-1.ics</d:href>
          <d:propstat>
            <d:prop><c:calendar-data/></d:prop>
            <d:status>HTTP/1.1 404 Not Found</d:status>
          </d:propstat>
          <d:propstat>
            <d:prop><d:getetag>"etag-1"</d:getetag></d:prop>
            <d:status>HTTP/1.1 200 OK</d:status>
          </d:propstat>
        </d:response>
        <d:sync-token>https://example.com/sync/new-token</d:sync-token>
      </d:multistatus>
      """

      assert {:withheld, ["/calendars/alice/cal/event-1.ics"], {[], [], _token}} =
               SyncCollectionReport.parse_response(body, @calendar_url)
    end

    # Some servers list the calendar among its own changes; there is no event
    # data to ask for, so the delta stands without it.
    test "the calendar itself listed among its changes withholds nothing" do
      assert {:ok, {[], [], "token-11"}} =
               "/calendars/alice/cal"
               |> calendar_entry("")
               |> SyncCollectionReport.parse_response(@calendar_url)
    end

    # RFC 6578, Section 3.6: a 507 on the calendar says the delta was cut
    # short. That is not an entry to pass over.
    test "a verdict on the request, reported on the calendar's own entry, still counts" do
      assert {:withheld, ["/calendars/alice/cal/"], _delta} =
               "/calendars/alice/cal/"
               |> calendar_entry("<d:status>HTTP/1.1 507 Insufficient Storage</d:status>")
               |> SyncCollectionReport.parse_response(@calendar_url)
    end

    defp calendar_entry(href, status) do
      """
      <?xml version="1.0" encoding="utf-8"?>
      <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
        <d:response>
          <d:href>#{href}</d:href>
          #{status}
          <d:propstat>
            <d:prop><d:getetag>"etag-cal"</d:getetag></d:prop>
            <d:status>HTTP/1.1 200 OK</d:status>
          </d:propstat>
        </d:response>
        <d:sync-token>token-11</d:sync-token>
      </d:multistatus>
      """
    end

    test "a resource the server removed with a 410 is treated as deleted" do
      body = """
      <?xml version="1.0" encoding="utf-8"?>
      <d:multistatus xmlns:d="DAV:">
        <d:response>
          <d:href>/calendars/alice/cal/gone.ics</d:href>
          <d:status>HTTP/1.1 410 Gone</d:status>
        </d:response>
        <d:sync-token>token-9</d:sync-token>
      </d:multistatus>
      """

      assert {:ok, {[], ["/calendars/alice/cal/gone.ics"], "token-9"}} =
               SyncCollectionReport.parse_response(body, @calendar_url)
    end

    test "an unparsable event is dropped without failing the whole delta" do
      body = """
      <?xml version="1.0" encoding="utf-8"?>
      <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
        <d:response>
          <d:href>/calendars/alice/cal/broken.ics</d:href>
          <d:propstat>
            <d:prop>
              <d:getetag>"etag-broken"</d:getetag>
              <c:calendar-data>not an icalendar document</c:calendar-data>
            </d:prop>
            <d:status>HTTP/1.1 200 OK</d:status>
          </d:propstat>
        </d:response>
        <d:sync-token>token-10</d:sync-token>
      </d:multistatus>
      """

      log =
        capture_log(fn ->
          assert {:ok, {[], [], "token-10"}} =
                   SyncCollectionReport.parse_response(body, @calendar_url)
        end)

      assert log =~ "held events that are not iCalendar"
    end
  end

  describe "parse_ctag_response/1" do
    test "extracts a getctag value when the server includes one" do
      body = """
      <?xml version="1.0"?>
      <d:multistatus xmlns:d="DAV:" xmlns:cs="http://calendarserver.org/ns/">
        <d:response>
          <d:href>/calendars/alice/cal/</d:href>
          <d:propstat>
            <d:prop>
              <cs:getctag>"ctag-7"</cs:getctag>
            </d:prop>
            <d:status>HTTP/1.1 200 OK</d:status>
          </d:propstat>
        </d:response>
      </d:multistatus>
      """

      assert {:ok, "\"ctag-7\""} = SyncCollectionReport.parse_ctag_response(body)
    end

    test "returns nil when the server omits the getctag property" do
      body = """
      <?xml version="1.0"?>
      <d:multistatus xmlns:d="DAV:">
      </d:multistatus>
      """

      assert {:ok, nil} = SyncCollectionReport.parse_ctag_response(body)
    end

    test "returns {:ok, nil} for malformed XML" do
      assert {:ok, nil} = SyncCollectionReport.parse_ctag_response("not xml at all")
    end
  end
end
