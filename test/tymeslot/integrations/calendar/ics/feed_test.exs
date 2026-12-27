defmodule Tymeslot.Integrations.Calendar.Ics.FeedTest do
  use Tymeslot.HttpTransportCase, async: true
  @moduletag :integrations

  alias Tymeslot.Integrations.Calendar.Ics.Feed

  # Exercises the real HTTPClient → Req → Req.Test path, so redirect handling
  # and status classification are covered as they actually run rather than
  # through a stubbed client module. SSRF guarding itself is covered by
  # FeedSsrfTest, alongside this module.

  @ics """
  BEGIN:VCALENDAR
  VERSION:2.0
  PRODID:-//Example Corp//Publisher//EN
  BEGIN:VEVENT
  UID:event-one@example.com
  DTSTART:20260810T090000Z
  DTEND:20260810T100000Z
  SUMMARY:Sprint planning
  END:VEVENT
  BEGIN:VEVENT
  UID:event-two@example.com
  DTSTART:20260811T140000Z
  DTEND:20260811T150000Z
  SUMMARY:Retro
  END:VEVENT
  END:VCALENDAR
  """

  defp stub_ics(body, status \\ 200) do
    ReqTest.stub(:tymeslot_http, fn conn ->
      conn
      |> Conn.put_resp_header("content-type", "text/calendar")
      |> Conn.send_resp(status, body)
    end)
  end

  describe "fetch_if_changed/3" do
    @feed "https://feeds.example.com/calendar.ics"

    test "sends the publisher's validators back and takes a 304 for an unchanged feed" do
      test_pid = self()

      ReqTest.stub(:tymeslot_http, fn conn ->
        conditions = for {"if-" <> _rest, _value} = header <- conn.req_headers, do: header
        send(test_pid, {:conditions, Enum.sort(conditions)})

        if conditions == [] do
          conn
          |> Conn.put_resp_header("etag", ~s("v1"))
          |> Conn.put_resp_header("last-modified", "Mon, 10 Aug 2026 09:00:00 GMT")
          |> Conn.send_resp(200, @ics)
        else
          Conn.send_resp(conn, 304, "")
        end
      end)

      assert {:ok, document, validator} = Feed.fetch_if_changed(@feed, nil)
      assert {:ok, [_first, _second], []} = Feed.parse(document)
      assert_received {:conditions, []}

      assert :not_modified = Feed.fetch_if_changed(@feed, validator)

      assert_received {:conditions,
                       [
                         {"if-modified-since", "Mon, 10 Aug 2026 09:00:00 GMT"},
                         {"if-none-match", ~s("v1")}
                       ]}
    end

    test "takes the same body again for an unchanged feed, and another one for a changed feed" do
      stub_ics(@ics)
      assert {:ok, _document, validator} = Feed.fetch_if_changed(@feed, nil)
      assert :not_modified = Feed.fetch_if_changed(@feed, validator)

      stub_ics(String.replace(@ics, "Retro", "Review"))
      assert {:ok, document, changed} = Feed.fetch_if_changed(@feed, validator)
      assert {:ok, events, []} = Feed.parse(document)
      assert Enum.map(events, & &1[:summary]) == ["Sprint planning", "Review"]
      assert changed != validator
    end

    test "a 304 nobody asked for is a failure, not an unchanged feed" do
      stub_ics("", 304)

      assert {:error, {:http_status, 304}} = Feed.fetch_if_changed(@feed, nil)
    end
  end

  describe "probe/2" do
    @feed "https://feeds.example.com/calendar.ics"

    test "is satisfied by an answer, whatever its body holds" do
      stub_ics("not a calendar")
      assert :ok = Feed.probe(@feed)
    end

    test "is satisfied by a feed past the size a sync reads" do
      stub_ics(String.duplicate("x", Feed.max_feed_bytes() + 1))
      assert :ok = Feed.probe(@feed)
    end

    test "reports a refused and a failing feed as a fetch does" do
      stub_ics("", 403)
      assert {:error, :unauthorised} = Feed.probe(@feed)

      stub_ics("", 503)
      assert {:error, {:http_status, 503}} = Feed.probe(@feed)
    end

    test "follows a redirect to the real feed location" do
      stub_redirect_chain(2)
      assert :ok = Feed.probe("https://feeds.example.com/hop/0")
    end
  end

  describe "fetch_events/2" do
    test "parses every VEVENT in the feed" do
      stub_ics(@ics)

      assert {:ok, events, []} = Feed.fetch_events("https://feeds.example.com/calendar.ics")
      assert length(events) == 2
      assert Enum.map(events, & &1[:summary]) == ["Sprint planning", "Retro"]
    end

    test "treats 401 as unauthorised so the worker can stop retrying" do
      stub_ics("", 401)

      assert {:error, :unauthorised} = Feed.fetch_events("https://feeds.example.com/calendar.ics")
    end

    test "treats 403 as unauthorised" do
      stub_ics("", 403)

      assert {:error, :unauthorised} = Feed.fetch_events("https://feeds.example.com/calendar.ics")
    end

    test "reports a missing feed separately from an unauthorised one" do
      stub_ics("", 404)

      assert {:error, :not_found} = Feed.fetch_events("https://feeds.example.com/calendar.ics")
    end

    test "reports any other failing status with its code" do
      stub_ics("", 503)

      assert {:error, {:http_status, 503}} =
               Feed.fetch_events("https://feeds.example.com/calendar.ics")
    end

    test "rejects a body that is not iCalendar" do
      stub_ics("<html><body>Sign in to continue</body></html>")

      assert {:error, :invalid_ics} = Feed.fetch_events("https://feeds.example.com/calendar.ics")
    end

    test "rejects a feed of more lines than a calendar of that size holds" do
      stub_ics(String.replace(@ics, "SUMMARY:Retro\n", String.duplicate("X:\n", 600_000)))

      assert {:error, :too_large} = Feed.fetch_events("https://feeds.example.com/calendar.ics")
    end

    test "rejects a feed larger than the size cap" do
      oversized = String.duplicate("x", Feed.max_feed_bytes() + 1)
      stub_ics(oversized)

      assert {:error, :too_large} = Feed.fetch_events("https://feeds.example.com/calendar.ics")
    end

    test "follows a redirect to the real feed location" do
      stub_sequential(
        fn conn ->
          conn
          |> Conn.put_resp_header("location", "https://cdn.example.com/real.ics")
          |> Conn.send_resp(302, "")
        end,
        fn conn ->
          assert conn.host == "cdn.example.com"
          Conn.send_resp(conn, 200, @ics)
        end
      )

      assert {:ok, [_first, _second], []} =
               Feed.fetch_events("https://feeds.example.com/calendar.ics")
    end

    test "follows its full two-hop redirect budget" do
      # Three requests: the feed URL, one hop, and a second hop that answers.
      stub_redirect_chain(2)

      assert {:ok, [_first, _second], []} =
               Feed.fetch_events("https://feeds.example.com/hop/0")
    end

    test "refuses the hop one past the budget even when it would have answered" do
      # Identical to the test above but with the calendar one hop further away,
      # so the only thing standing between the fetch and a valid feed is the
      # two-hop budget.
      stub_redirect_chain(3)

      assert {:error, :too_many_redirects} =
               Feed.fetch_events("https://feeds.example.com/hop/0")
    end

    test "follows a hop that stays on plain http" do
      # The feed fetcher deliberately does not enforce HTTPS: SSRF is handled
      # by the guard inside `HTTPClient`, and self-hosters publish feeds over
      # http on internal networks. Tightening the shared hop resolver to https
      # would break them silently.
      stub_sequential(
        fn conn ->
          conn
          |> Conn.put_resp_header("location", "http://cdn.example.com/real.ics")
          |> Conn.send_resp(302, "")
        end,
        fn conn ->
          assert conn.scheme == :http
          Conn.send_resp(conn, 200, @ics)
        end
      )

      assert {:ok, [_first, _second], []} =
               Feed.fetch_events("https://feeds.example.com/calendar.ics")
    end

    test "reports a hop pointing at a non-http scheme as the status it was" do
      stub_sequential(
        fn conn ->
          conn
          |> Conn.put_resp_header("location", "ftp://files.example.com/real.ics")
          |> Conn.send_resp(302, "")
        end,
        fn conn -> flunk("an ftp Location must never be fetched, got #{conn.request_path}") end
      )

      assert {:error, {:http_status, 302}} =
               Feed.fetch_events("https://feeds.example.com/hop/0")
    end

    test "gives up rather than following a redirect loop" do
      ReqTest.stub(:tymeslot_http, fn conn ->
        conn
        |> Conn.put_resp_header("location", "https://feeds.example.com/calendar.ics")
        |> Conn.send_resp(302, "")
      end)

      assert {:error, :too_many_redirects} =
               Feed.fetch_events("https://feeds.example.com/calendar.ics")
    end
  end

  describe "normalise_url/1" do
    test "rewrites the webcal scheme vendors hand out" do
      assert Feed.normalise_url("webcal://feeds.example.com/calendar.ics") ==
               "https://feeds.example.com/calendar.ics"
    end

    test "leaves an https URL untouched" do
      assert Feed.normalise_url("https://feeds.example.com/calendar.ics") ==
               "https://feeds.example.com/calendar.ics"
    end

    test "rewrites the webcal scheme regardless of casing" do
      assert Feed.normalise_url("WebCal://feeds.example.com/calendar.ics") ==
               "https://feeds.example.com/calendar.ics"

      assert Feed.normalise_url("WEBCAL://feeds.example.com/calendar.ics") ==
               "https://feeds.example.com/calendar.ics"
    end

    test "trims surrounding whitespace before rewriting the scheme" do
      assert Feed.normalise_url("  webcal://feeds.example.com/calendar.ics  ") ==
               "https://feeds.example.com/calendar.ics"
    end

    test "trims surrounding whitespace on non-webcal URLs" do
      assert Feed.normalise_url("  https://feeds.example.com/calendar.ics  ") ==
               "https://feeds.example.com/calendar.ics"
    end
  end

  describe "error_message/1" do
    @error_cases [
      {:unauthorised, "revoked"},
      {:not_found, "404"},
      {:invalid_ics, ".ics"},
      {:too_large, "too large"},
      {:busy, "Tymeslot is busy"},
      {:too_many_redirects, "redirected too many"},
      {:missing_url, "Enter"},
      {{:blocked, "URL resolves to a private or local network address"}, "blocked"},
      {{:http_status, 503}, "503"},
      {:some_unmapped_reason, "Could not reach"}
    ]

    for {error, expected_fragment} <- @error_cases do
      test "#{inspect(error)} returns a message mentioning #{inspect(expected_fragment)}" do
        message = Feed.error_message(unquote(Macro.escape(error)))

        assert message != ""
        assert message =~ unquote(expected_fragment)
      end
    end

    test "every declared error value gets a distinct message" do
      messages = Enum.map(@error_cases, fn {error, _fragment} -> Feed.error_message(error) end)

      assert Enum.uniq(messages) == messages
    end
  end

  # Serves `hops` redirects at /hop/0../hop/<hops-1> and the calendar itself at
  # /hop/<hops>, so a budget that is one too small never reaches the feed and
  # one too large reaches it a hop early.
  defp stub_redirect_chain(hops) do
    ReqTest.stub(:tymeslot_http, fn conn ->
      n = conn.request_path |> String.split("/") |> List.last() |> String.to_integer()

      if n >= hops do
        Conn.send_resp(conn, 200, @ics)
      else
        conn
        |> Conn.put_resp_header("location", "https://feeds.example.com/hop/#{n + 1}")
        |> Conn.send_resp(302, "")
      end
    end)
  end
end
