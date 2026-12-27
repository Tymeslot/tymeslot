defmodule Tymeslot.Integrations.Calendar.CalDAV.XmlHandlerUnreadableDataTest do
  @moduledoc """
  A calendar-query answer listing resources whose calendar data is missing or
  is not iCalendar: unknown events, which must never read as an empty calendar.
  """

  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :integrations

  alias Tymeslot.Integrations.Calendar.CalDAV.XmlHandler
  alias Tymeslot.Test.LogCapture

  defp resource(name, properties, status \\ "200 OK") do
    """
    <D:response>
      <D:href>/calendars/user/personal/#{name}.ics</D:href>
      <D:propstat>
        <D:prop>#{properties}</D:prop>
        <D:status>HTTP/1.1 #{status}</D:status>
      </D:propstat>
    </D:response>
    """
  end

  defp calendar_data(body), do: "<C:calendar-data>#{body}</C:calendar-data>"

  defp multistatus(resources) do
    """
    <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
    #{Enum.join(resources)}
    </D:multistatus>
    """
  end

  for {label, properties, status} <- [
        {"empty data", "<C:calendar-data/>", "200 OK"},
        {"data reported as not found", "<C:calendar-data/>", "404 Not Found"},
        {"the etag alone", "<D:getetag>\"e\"</D:getetag>", "200 OK"},
        {"something other than iCalendar", "<C:calendar-data>&lt;html/&gt;</C:calendar-data>",
         "200 OK"}
      ] do
    @properties properties
    @status status

    test "is an error, not an empty calendar, when every resource has #{label}" do
      xml =
        multistatus([resource("a", @properties, @status), resource("b", @properties, @status)])

      assert XmlHandler.parse_calendar_query(xml) == {:error, :unreadable_calendar_data}
    end
  end

  test "a resource that is iCalendar without an event was read" do
    todo = calendar_data("BEGIN:VCALENDAR\nBEGIN:VTODO\nUID:t\nEND:VTODO\nEND:VCALENDAR")

    assert XmlHandler.parse_calendar_query(multistatus([resource("todo", todo)])) ==
             {:ok,
              %{
                events: [],
                skipped: [],
                read_hrefs: ["/calendars/user/personal/todo.ics"],
                unreadable_hrefs: []
              }}
  end

  test "names the resources it could not read beside the ones it could" do
    todo = calendar_data("BEGIN:VCALENDAR\nBEGIN:VTODO\nUID:t\nEND:VTODO\nEND:VCALENDAR")

    xml =
      multistatus([
        resource("todo", todo),
        resource("empty", "<C:calendar-data/>"),
        resource("garbled", calendar_data("not iCalendar"))
      ])

    assert {:ok, %{events: [], read_hrefs: read, unreadable_hrefs: unreadable}} =
             XmlHandler.parse_calendar_query(xml)

    assert read == ["/calendars/user/personal/todo.ics"]

    assert unreadable == [
             "/calendars/user/personal/empty.ics",
             "/calendars/user/personal/garbled.ics"
           ]
  end

  # How a WebDAV server says that it cut its answer short.
  test "a listing that holds only an error for the calendar itself is not an empty one" do
    xml =
      multistatus([
        """
        <D:response>
          <D:href>/calendars/user/personal/</D:href>
          <D:status>HTTP/1.1 507 Insufficient Storage</D:status>
        </D:response>
        """
      ])

    assert XmlHandler.parse_calendar_query(xml,
             calendar_url: "https://caldav.example.com/calendars/user/personal/"
           ) == {:error, :unreadable_calendar_data}
  end

  describe "a listing cut short" do
    @calendar_url "https://caldav.example.com/calendars/user/personal/"

    defp verdict(href, status) do
      """
      <D:response>
        <D:href>#{href}</D:href>
        <D:status>HTTP/1.1 #{status}</D:status>
      </D:response>
      """
    end

    defp event(uid) do
      calendar_data(
        "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:#{uid}\nDTSTART:20300601T100000Z\n" <>
          "DTEND:20300601T110000Z\nEND:VEVENT\nEND:VCALENDAR"
      )
    end

    test "is unreadable, whatever it holds, and cannot be completed by href" do
      for {href, status} <- [
            {"/calendars/user/personal/", "507 Insufficient Storage"},
            {"/calendars/user/personal", "500 Internal Server Error"},
            # The server's own name for the calendar.
            {"/dav/7/personal/", "507 Insufficient Storage"}
          ] do
        xml =
          multistatus([
            resource("a", event("a")),
            resource("b", "<C:calendar-data/>"),
            verdict(href, status)
          ])

        assert {href, XmlHandler.parse_calendar_query(xml, calendar_url: @calendar_url)} ==
                 {href, {:error, :unreadable_calendar_data}}

        assert XmlHandler.hrefs_without_data(xml, @calendar_url) == []
      end
    end

    test "is not what an error for one event makes it" do
      gone = "/calendars/user/personal/b.ics"
      xml = multistatus([resource("a", event("a")), verdict(gone, "404 Not Found")])

      assert {:ok, %{events: [%{uid: "a"}], unreadable_hrefs: [^gone]}} =
               XmlHandler.parse_calendar_query(xml, calendar_url: @calendar_url)
    end
  end

  test "reads the events beside a malformed one, and names their resource as unreadable" do
    occurrence =
      "BEGIN:VEVENT\nUID:series\nRECURRENCE-ID:20300608T100000Z\nDTSTART:whenever\nEND:VEVENT"

    series =
      calendar_data(
        "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:series\nDTSTART:20300601T100000Z\n" <>
          "DTEND:20300601T110000Z\nRRULE:FREQ=WEEKLY\nEND:VEVENT\n#{occurrence}\nEND:VCALENDAR"
      )

    assert {:ok, listing} =
             XmlHandler.parse_calendar_query(multistatus([resource("series", series)]))

    assert %{events: [%{uid: "series", recurrence_rule: "FREQ=WEEKLY"}], read_hrefs: []} = listing
    assert listing.unreadable_hrefs == ["/calendars/user/personal/series.ics"]
  end

  test "logs the unreadable resources once, by count and never by content" do
    xml =
      multistatus([
        resource("a", "<C:calendar-data/>", "404 Not Found"),
        resource("b", calendar_data("private notes"))
      ])

    LogCapture.attach(scope: :test)
    XmlHandler.parse_calendar_query(xml, log_context: [calendar_integration_id: 4_217])

    assert_receive {:captured_log, %{level: :warning, meta: meta} = log}
    refute_receive {:captured_log, _second}, 50

    assert %{
             calendar_integration_id: 4_217,
             response_count: 2,
             unreadable_count: 2,
             without_data_count: 1,
             largest_unreadable_bytes: 13,
             unreadable_statuses: ["404", "200"]
           } = meta

    refute inspect(log) =~ "private notes"
  end
end
