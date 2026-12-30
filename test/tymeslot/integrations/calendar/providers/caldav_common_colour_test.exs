defmodule Tymeslot.Integrations.Calendar.Providers.CaldavCommonColourTest do
  @moduledoc """
  A colour-only write to a CalDAV event. Its payload holds a colour and no
  other field of the event, so it has to patch the cached document: an event
  built from the payload would lose the repeat rule, the guests and the alarms.
  """
  use Tymeslot.HttpTransportCase, async: true

  @moduletag :calendar
  @moduletag :integrations

  alias Tymeslot.Integrations.Calendar.CalDAV.Client
  alias Tymeslot.Integrations.Calendar.ICalBuilder.LineFolder
  alias Tymeslot.Integrations.Calendar.Providers.CaldavCommon

  @client %Client{
    base_url: "https://caldav.example.com",
    username: "user",
    password: "pass",
    calendar_paths: ["/calendars/user/personal/"],
    provider: :caldav
  }

  @href "/calendars/user/family/series.ics"

  @stored_ical """
  BEGIN:VCALENDAR\r
  VERSION:2.0\r
  BEGIN:VEVENT\r
  UID:series-1\r
  DTSTAMP:20260901T090000Z\r
  DTSTART:20260910T090000Z\r
  DTEND:20260910T100000Z\r
  RRULE:FREQ=WEEKLY;BYDAY=TH\r
  SUMMARY:Sprint review\r
  COLOR:red\r
  ATTENDEE;PARTSTAT=ACCEPTED;CN=Ada:mailto:ada@example.com\r
  BEGIN:VALARM\r
  ACTION:DISPLAY\r
  TRIGGER:-PT15M\r
  END:VALARM\r
  END:VEVENT\r
  END:VCALENDAR\r
  """

  test "changes the colour alone, conditionally on the cached etag, at the event's own address" do
    test_pid = self()

    ReqTest.stub(:tymeslot_http, fn conn ->
      {:ok, body, conn} = Conn.read_body(conn)

      send(
        test_pid,
        {:request, conn.method, conn.request_path, Conn.get_req_header(conn, "if-match"), body}
      )

      Conn.send_resp(conn, 204, "")
    end)

    assert :ok = write_colour(%{})

    # The first request is the write: no probe reads a newer etag beforehand.
    assert_received {:request, method, path, if_match, body}
    assert {method, path, if_match} == {"PUT", @href, ["\"cached-etag\""]}
    refute_received {:request, _method, _path, _if_match, _body}

    stored = lines(@stored_ical)
    sent = lines(body)

    assert sent -- stored == ["COLOR:royalblue"]
    assert stored -- sent == ["COLOR:red"]
  end

  test "writes nothing until a sync has cached the document to patch" do
    ReqTest.stub(:tymeslot_http, fn _conn -> flunk("a request went out") end)

    assert write_colour(%{raw_ical: nil, etag: nil}) == {:error, :raw_ical_unavailable}
  end

  # The payload `ColourWriteBackWorker` sends.
  defp write_colour(changes) do
    payload =
      Map.merge(
        %{
          colour_only: true,
          colour: "blueberry",
          calendar_id: "/calendars/user/family/",
          provider_event_id: @href,
          raw_ical: @stored_ical,
          etag: "\"cached-etag\""
        },
        changes
      )

    CaldavCommon.update_event(@client, "series-1", payload, skip_breaker: true)
  end

  # Without the DTSTAMP, which every write renews.
  defp lines(document),
    do: document |> LineFolder.unfold_lines() |> Enum.reject(&String.starts_with?(&1, "DTSTAMP"))
end
