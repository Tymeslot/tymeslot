defmodule Tymeslot.Integrations.Calendar.Ics.FeedEncodingTest do
  @moduledoc """
  A subscribed feed whose text PostgreSQL would refuse as it stands, in an
  older encoding or with a null byte in it, still syncs, and its text reads as
  the publisher wrote it.
  """
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Test.ClockHelpers

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Integrations.Calendar.Ics.Feed
  alias Tymeslot.Integrations.Calendar.Ics.Provider
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.SyncIcsCalendarWorker

  @moduletag :calendar
  @moduletag :integrations

  @feed_url "https://feeds.example.com/secret-address/basic.ics"

  setup do
    freeze_clock(~U[2026-08-01 00:00:00Z])
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
  end

  # The bytes are written out, so that no test depends on how this file or the
  # code under test converts them.
  for {name, content_type, summary, expected} <- [
        {"ISO-8859-1", "text/calendar; charset=ISO-8859-1", "Caf\xE9 M\xFCller", "Café Müller"},
        {"Windows-1252, quotes and dashes included,", "text/calendar; charset=windows-1252",
         "\x93Caf\xE9\x94 \x96 \x80", "“Café” – €"},
        {"an older encoding it does not name", "text/calendar", "Caf\xE9 \x96 lunch",
         "Café – lunch"},
        {"ISO-8859-1 in name and UTF-8 in fact", "text/calendar; charset=ISO-8859-1",
         "Café Müller", "Café Müller"},
        {"UTF-8 with a broken character", ~s(text/calendar; charset="utf-8"), "Café \xE9 lunch",
         "Café \u{FFFD} lunch"},
        {"UTF-8 with a broken character, with no encoding named,", "text/calendar",
         "Café Müller \xE9 lunch", "Café Müller \u{FFFD} lunch"},
        {"UTF-8 with a broken character, named ISO-8859-1,", "text/calendar; charset=iso-8859-1",
         "Café Müller \xF0\x9F\x98", "Café Müller \u{FFFD}"},
        {"ISO-8859-1 with a pair of characters that is also valid UTF-8", "text/calendar",
         "\xABCAF\xC9\xBB \xE0 midi", "«CAFÉ» à midi"},
        {"ISO-8859-1 with one such pair and one other character", "text/calendar",
         "CAF\xC9\xBB \xE0 midi", "CAFÉ» à midi"},
        {"UTF-8 folded in the middle of a character", "text/calendar", "Café caf\xC3\r\n \xA9",
         "Café café"},
        {"UTF-8 with a null byte", "text/calendar; charset=utf-8", "Caf\0é", "Café"}
      ] do
    test "a feed in #{name} syncs" do
      stub_feed(feed(unquote(summary)), unquote(content_type))
      integration = subscription()

      assert :ok = sync(integration)

      assert [%{summary: unquote(expected)}] = cached(integration)
      assert Repo.reload!(integration).sync_error == nil
      assert {:ok, "Subscribed calendar reachable (1 events)"} = connection_test()
    end
  end

  for {name, encoding} <- [{"UTF-8", :utf8}, {"UTF-16", {:utf16, :little}}] do
    test "a feed that opens with a #{name} byte order mark syncs" do
      encoding = unquote(Macro.escape(encoding))
      text = :unicode.characters_to_binary(feed("Café"), :utf8, encoding)
      stub_feed(:unicode.encoding_to_bom(encoding) <> text, "text/calendar")
      integration = subscription()

      assert :ok = sync(integration)
      assert [%{summary: "Café"}] = cached(integration)
    end
  end

  test "text outside the summary is cleaned too" do
    stub_feed(
      """
      BEGIN:VCALENDAR
      VERSION:2.0
      BEGIN:VEVENT
      UID:r\xE9union\0@example.com
      DTSTART:20260810T090000Z
      DTEND:20260810T100000Z
      SUMMARY:Lunch
      LOCATION:Caf\xE9
      ATTENDEE;CN=Ren\xE9:mailto:rene@example.com
      END:VEVENT
      END:VCALENDAR
      """,
      "text/calendar"
    )

    integration = subscription()

    assert :ok = sync(integration)
    assert [%{uid: "réunion@example.com", location: "Café"} = event] = cached(integration)
    assert inspect(event.attendees) =~ "René"
  end

  # The digest is taken from the bytes received, so cleaning them does not make
  # an unchanged feed look changed.
  test "an unchanged feed is still recognised" do
    stub_feed(feed("Caf\xE9\0"), "text/calendar")

    assert {:ok, document, validator} = Feed.fetch_if_changed(@feed_url, nil)
    assert {:ok, [%{summary: "Café"}], []} = Feed.parse(document)
    assert validator.digest == :crypto.hash(:sha256, feed("Caf\xE9\0"))
    assert :not_modified = Feed.fetch_if_changed(@feed_url, validator)
  end

  defp feed(summary) do
    """
    BEGIN:VCALENDAR
    VERSION:2.0
    BEGIN:VEVENT
    UID:event@example.com
    DTSTART:20260810T090000Z
    DTEND:20260810T100000Z
    SUMMARY:#{summary}
    END:VEVENT
    END:VCALENDAR
    """
  end

  defp stub_feed(body, content_type) do
    ReqTest.stub(:tymeslot_http, fn conn ->
      Conn.send_resp(%{conn | resp_headers: [{"content-type", content_type}]}, 200, body)
    end)
  end

  defp subscription do
    insert(:calendar_integration,
      provider: "ics_url",
      base_url: "https://feeds.example.com",
      username_encrypted: nil,
      password_encrypted: nil,
      subscription_url_encrypted: Encryption.encrypt(@feed_url)
    )
  end

  defp sync(integration),
    do: perform_job(SyncIcsCalendarWorker, %{"calendar_integration_id" => integration.id})

  defp cached(integration),
    do: Repo.all_by(ProviderCalendarEventSchema, calendar_integration_id: integration.id)

  defp connection_test,
    do: Provider.perform_connection_test(%{subscription_url: @feed_url})
end
