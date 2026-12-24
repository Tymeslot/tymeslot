defmodule Tymeslot.Integrations.Calendar.CalDAV.SeriesLostAnswerTest do
  @moduledoc """
  A write to part of a CalDAV series whose answer is lost: the server stored
  it, or did not, and answered with an error or not at all. Whatever the
  answer was, no occurrence may go missing, no edit may be made twice, and an
  edit is only reported as saved when the server holds it.

  The server is `Tymeslot.CalDAVServer`, which keeps what it is sent, and
  what it holds afterwards is read as the sync reads it.
  """
  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :integrations

  alias Tymeslot.CalDAVServer
  alias Tymeslot.Integrations.Calendar.CalDAV.Client
  alias Tymeslot.Integrations.Calendar.CalDAV.EventProcessor
  alias Tymeslot.Integrations.Calendar.CalDAV.Events
  alias Tymeslot.Integrations.Calendar.CalDAV.SeriesWrites
  alias Tymeslot.Integrations.Calendar.ICalBuilder.LineFolder
  alias Tymeslot.Integrations.Calendar.RecurrenceExpander
  alias Tymeslot.Security.SsrfBlockedError

  @client %Client{
    base_url: "https://caldav.example.com",
    username: "user",
    password: "pass",
    calendar_paths: ["/cal/"],
    writable_calendar_paths: ["/cal/", "/other/"],
    provider: :caldav
  }

  @href "/cal/weekly-sync.ics"

  # Ten Mondays at 10:00 in Berlin from 5 January 2026, in winter time
  # (UTC+1) throughout: 5, 12, 19, 26 January, 2, 9, 16, 23 February, 2, 9
  # March.
  @series """
  BEGIN:VCALENDAR\r
  VERSION:2.0\r
  BEGIN:VEVENT\r
  UID:weekly-sync@example.com\r
  DTSTAMP:20260101T090000Z\r
  DTSTART;TZID=Europe/Berlin:20260105T100000\r
  DURATION:PT30M\r
  RRULE:FREQ=WEEKLY;COUNT=10\r
  SUMMARY:Weekly sync\r
  END:VEVENT\r
  END:VCALENDAR\r
  """

  @starts for week <- 0..9, do: DateTime.add(~U[2026-01-05 09:00:00Z], week * 7, :day)

  @ended_answers [504, 500, :closed, :timeout]

  setup do
    %{server: CalDAVServer.start(%{@href => @series})}
  end

  defp occurrence(changes) do
    %{
      href: @href,
      key: "20260126T100000",
      timezone: "Europe/Berlin",
      document: @series,
      etag: "\"etag-1\"",
      changes: changes
    }
  end

  defp opts, do: [skip_breaker: true, retry_opts: [initial_delay: 1]]

  defp split(changes \\ %{summary: "Renamed"}),
    do: Events.split_series(@client, "/cal/", occurrence(changes), opts())

  # One hour later: 10:00 to 11:00 in Berlin.
  @moved %{start_time: ~U[2026-01-26 10:00:00Z], end_time: ~U[2026-01-26 10:30:00Z]}

  defp move(changes \\ @moved),
    do: Events.update_series(@client, "/cal/", occurrence(changes), opts())

  # Every occurrence the server's resources hold, as the sync expands them.
  defp shown(server) do
    server
    |> CalDAVServer.hrefs()
    |> Enum.flat_map(fn href ->
      {:ok, events} = EventProcessor.parse_ical_events(CalDAVServer.document(server, href))

      Enum.flat_map(
        events,
        &RecurrenceExpander.expand(&1, ~U[2026-01-01 00:00:00Z], ~U[2026-06-01 00:00:00Z])
      )
    end)
    |> Enum.map(&{DateTime.shift_zone!(&1.start_time, "Etc/UTC"), &1.summary})
    |> Enum.sort_by(&elem(&1, 0), DateTime)
  end

  defp series(starts, summary), do: Enum.map(starts, &{&1, summary})
  defp untouched, do: series(@starts, "Weekly sync")

  defp split_at_the_fourth do
    {before, from} = Enum.split(@starts, 3)
    series(before, "Weekly sync") ++ series(from, "Renamed")
  end

  defp an_hour_later, do: Enum.map(@starts, &DateTime.add(&1, 1, :hour))

  defp writes(server),
    do: for({method, href} <- CalDAVServer.requests(server), method != :get, do: {method, href})

  # What a connection that never opened is reported as: refused, no route, a
  # certificate or protocol the handshake failed on, or an address the
  # client will not connect to.
  @unsent [
    :econnrefused,
    :nxdomain,
    :ehostunreach,
    :enetunreach,
    {:tls_alert, {:certificate_expired, ~c"TLS client: In state wait_cert_cr"}},
    {:tls_alert, {:unknown_ca, ~c"TLS client: In state wait_cert_cr"}},
    {:tls_alert, {:bad_certificate, ~c"TLS client: In state wait_cert_cr"}},
    {:tls_alert, {:protocol_version, ~c"TLS client: In state wait_sh"}},
    %SsrfBlockedError{url: "https://caldav.example.com", reason: :private_address}
  ]

  test "the series stands as the scenarios assume", %{server: server} do
    assert shown(server) == untouched()
  end

  describe "splitting a series" do
    for answer <- @ended_answers do
      test "a series ended but answered #{answer} is split once and keeps every occurrence", %{
        server: server
      } do
        CalDAVServer.script(server, :put, [:ok, {:stored, unquote(answer)}])

        assert {:ok, %{document: head, tail: %{href: tail_href}}} = split()

        assert shown(server) == split_at_the_fourth()
        assert CalDAVServer.document(server, @href) == head
        assert writes(server) == [{:put, tail_href}, {:put, @href}]
      end

      test "a tail created but answered #{answer} is recognised, not left beside the series", %{
        server: server
      } do
        CalDAVServer.script(server, :put, [{:stored, unquote(answer)}])

        assert {:ok, %{tail: %{href: tail_href}}} = split()

        assert shown(server) == split_at_the_fourth()
        assert CalDAVServer.hrefs(server) == Enum.sort([@href, tail_href])
      end
    end

    test "a series not ended is ended on the second attempt", %{server: server} do
      CalDAVServer.script(server, :put, [:ok, {:lost, 504}])

      assert {:ok, %{tail: _tail}} = split()
      assert shown(server) == split_at_the_fourth()
    end

    test "a series ended on the second attempt, answered 504 too, is split", %{server: server} do
      CalDAVServer.script(server, :put, [:ok, {:lost, 504}, {:stored, 504}])

      assert {:ok, %{tail: _tail}} = split()
      assert shown(server) == split_at_the_fourth()
    end

    test "a series the server refuses to end loses the tail again and stands as it was", %{
      server: server
    } do
      CalDAVServer.script(server, :put, [:ok, {:lost, 403}])

      assert split() == {:error, :forbidden}
      assert shown(server) == untouched()
      assert CalDAVServer.hrefs(server) == [@href]
    end

    # An answer says no more for being lost twice: the server may be working
    # on the first write still, under an ETag that has not changed.
    for answer <- [502, 504, 500, :closed] do
      test "a series ended after two answers were lost to #{answer} keeps every occurrence", %{
        server: server
      } do
        CalDAVServer.script(server, :put, [
          :ok,
          {:held, unquote(answer)},
          {:lost, unquote(answer)}
        ])

        assert {:error, {:unconfirmed, _reason}} = split()

        CalDAVServer.release(server)
        assert shown(server) == split_at_the_fourth()
      end
    end

    test "a refusal of the second attempt does not settle the first", %{server: server} do
      CalDAVServer.script(server, :put, [:ok, {:held, 504}, {:lost, 403}])

      assert split() == {:error, {:unconfirmed, :forbidden}}

      CalDAVServer.release(server)
      assert shown(server) == split_at_the_fourth()
    end

    test "a tail stored after its answer was lost leaves the split unconfirmed", %{server: server} do
      CalDAVServer.script(server, :put, [{:held, 504}])

      assert split() == {:error, {:unconfirmed, :service_unavailable}}
      assert shown(server) == untouched()

      CalDAVServer.release(server)
      assert length(CalDAVServer.hrefs(server)) == 2
    end

    test "with the series unreadable, the tail stays and the split is unconfirmed", %{
      server: server
    } do
      CalDAVServer.script(server, :put, [:ok, {:stored, 504}])
      CalDAVServer.script(server, :get, [{:lost, 503}, {:lost, 503}])

      assert split() == {:error, {:unconfirmed, :service_unavailable}}
      assert shown(server) == split_at_the_fourth()
      refute Enum.any?(writes(server), &match?({:delete, _href}, &1))
    end

    # The server may still be working on it, and store it after the read.
    test "a write that timed out is not taken for refused, nor sent again", %{server: server} do
      CalDAVServer.script(server, :put, [:ok, {:lost, :timeout}])

      assert split() == {:error, {:unconfirmed, :server_unresponsive}}
      assert length(CalDAVServer.hrefs(server)) == 2
      assert [{:put, _tail}, {:put, @href}] = writes(server)
    end

    test "a write that would leave no time to read it back is not sent", %{server: server} do
      deadline = System.monotonic_time(:millisecond) + 10_000
      opts = Keyword.put(opts(), :deadline, deadline)
      occurrence = occurrence(%{summary: "Renamed"})

      assert Events.split_series(@client, "/cal/", occurrence, opts) == {:error, :timeout}
      assert CalDAVServer.requests(server) == []
    end

    test "a write that found no connection has stored nothing", %{server: server} do
      kept =
        Enum.reject(@unsent, fn reason ->
          CalDAVServer.script(server, :put, [:ok, {:lost, reason}, {:lost, reason}])

          split() == {:error, :network_error} and CalDAVServer.hrefs(server) == [@href]
        end)

      assert kept == []
      assert shown(server) == untouched()
    end

    test "an alert that may come after the request does not count as unsent", %{server: server} do
      alert = {:tls_alert, {:internal_error, ~c"TLS client: In state connection"}}
      CalDAVServer.script(server, :put, [:ok, {:held, alert}, {:lost, alert}])

      assert split() == {:error, {:unconfirmed, :network_error}}

      CalDAVServer.release(server)
      assert shown(server) == split_at_the_fourth()
    end

    test "a series changed by somebody else after a lost answer is split from their copy", %{
      server: server
    } do
      theirs =
        String.replace(@series, "SUMMARY:Weekly sync", "LOCATION:Room 4\r\nSUMMARY:Weekly sync")

      CalDAVServer.script(server, :put, [:ok, {:overtaken, theirs, 504}])

      assert {:ok, %{document: head, tail: %{document: tail}}} = split()
      assert "LOCATION:Room 4" in LineFolder.unfold_lines(head)
      assert "LOCATION:Room 4" in LineFolder.unfold_lines(tail)
      assert shown(server) == split_at_the_fourth()
    end

    test "made again from the outdated copy after an unconfirmed one, it is refused", %{
      server: server
    } do
      CalDAVServer.script(server, :put, [:ok, {:stored, 504}])
      CalDAVServer.script(server, :get, [{:lost, 503}, {:lost, 503}])
      assert {:error, {:unconfirmed, _reason}} = split()

      assert split() == {:error, :ends_before}
      assert shown(server) == split_at_the_fourth()
    end

    # Their rule may have been written over the ended one, or before it.
    test "a rule changed by somebody else after a lost answer leaves the tail", %{server: server} do
      theirs = String.replace(@series, "COUNT=10", "COUNT=20")
      CalDAVServer.script(server, :put, [:ok, {:overtaken, theirs, 504}])

      assert split() == {:error, {:unconfirmed, :service_unavailable}}
      assert CalDAVServer.document(server, @href) == theirs
      assert length(CalDAVServer.hrefs(server)) == 2
    end

    test "a tail that stays beside a series not ended is not a clean failure", %{server: server} do
      CalDAVServer.script(server, :put, [:ok, {:lost, 403}])
      CalDAVServer.script(server, :delete, [{:lost, 503}, {:lost, 503}])

      assert split() == {:error, {:unconfirmed, :forbidden}}
      assert length(CalDAVServer.hrefs(server)) == 2
    end

    test "a tail not there after a timeout may still be stored", %{server: server} do
      CalDAVServer.script(server, :put, [{:lost, :timeout}])

      assert split() == {:error, {:unconfirmed, :server_unresponsive}}
      assert shown(server) == untouched()
    end

    test "a tail neither found nor deleted leaves the edit unconfirmed", %{server: server} do
      CalDAVServer.script(server, :put, [{:stored, 504}])
      CalDAVServer.script(server, :get, [{:lost, 503}, {:lost, 503}])
      CalDAVServer.script(server, :delete, [{:lost, 503}, {:lost, 503}])

      assert split() == {:error, {:unconfirmed, :service_unavailable}}
      assert CalDAVServer.document(server, @href) == @series
    end

    test "a tail that cannot be read is deleted, as the series is untouched", %{server: server} do
      CalDAVServer.script(server, :put, [{:stored, 504}])
      CalDAVServer.script(server, :get, [{:lost, 503}, {:lost, 503}])

      assert split() == {:error, :service_unavailable}
      assert shown(server) == untouched()
      assert CalDAVServer.hrefs(server) == [@href]
    end

    test "a tail neither read nor there to delete may still be stored", %{server: server} do
      CalDAVServer.script(server, :put, [{:held, 504}])
      CalDAVServer.script(server, :get, [{:lost, 503}, {:lost, 503}])

      assert split() == {:error, {:unconfirmed, :service_unavailable}}

      CalDAVServer.release(server)
      assert length(CalDAVServer.hrefs(server)) == 2
    end
  end

  # The cache holds the ETag of the last sync, but what a read returns
  # cannot be compared with it, so it does not show that the series changed.
  describe "splitting a series whose reads carry no comparable ETag" do
    for etags <- [:none, :weak] do
      test "one still being ended after a timeout keeps the one tail (#{etags})" do
        server = CalDAVServer.start(%{@href => @series}, unquote(etags))
        CalDAVServer.script(server, :put, [:ok, {:held, :timeout}])

        assert split() == {:error, {:unconfirmed, :server_unresponsive}}
        assert [{:put, _tail}, {:put, @href}] = writes(server)

        CalDAVServer.release(server)
        assert shown(server) == split_at_the_fourth()
      end

      test "one ended but answered 504 is split (#{etags})" do
        server = CalDAVServer.start(%{@href => @series}, unquote(etags))
        CalDAVServer.script(server, :put, [:ok, {:stored, 504}])

        assert {:ok, %{tail: _tail}} = split()
        assert shown(server) == split_at_the_fourth()
      end
    end
  end

  describe "moving every occurrence" do
    for answer <- @ended_answers do
      test "a move stored but answered #{answer} is made once", %{server: server} do
        CalDAVServer.script(server, :put, [{:stored, unquote(answer)}])

        assert {:ok, %{document: document}} = move()

        assert shown(server) == series(an_hour_later(), "Weekly sync")
        assert CalDAVServer.document(server, @href) == document
      end
    end

    test "a move lost once is made on the second attempt", %{server: server} do
      CalDAVServer.script(server, :put, [{:lost, 504}])

      assert {:ok, _written} = move()
      assert shown(server) == series(an_hour_later(), "Weekly sync")
    end

    test "a move whose answer was lost twice may still be made", %{server: server} do
      CalDAVServer.script(server, :put, [{:held, 504}, {:lost, 504}])

      assert move() == {:error, {:unconfirmed, :service_unavailable}}

      CalDAVServer.release(server)
      assert shown(server) == series(an_hour_later(), "Weekly sync")
    end

    test "made again from the outdated copy, it moves no further and keeps the rest", %{
      server: server
    } do
      CalDAVServer.script(server, :put, [{:stored, 504}])
      CalDAVServer.script(server, :get, [{:lost, 503}, {:lost, 503}])
      assert move() == {:error, {:unconfirmed, :service_unavailable}}

      assert {:ok, _written} = move(Map.put(@moved, :summary, "Renamed"))
      assert shown(server) == series(an_hour_later(), "Renamed")
    end

    test "a series somebody else moved elsewhere is not moved on top of that", %{server: server} do
      theirs = String.replace(@series, "20260105T100000", "20260105T140000")
      CalDAVServer.store(server, @href, theirs)

      assert move() == {:error, :precondition_failed}
      assert CalDAVServer.document(server, @href) == theirs
    end
  end

  describe "an edit that leaves the timing alone" do
    # The timing matches whether or not it arrived, so a match alone must
    # not pass for a saved edit.
    test "a lost change of title is made again rather than taken for saved", %{server: server} do
      CalDAVServer.script(server, :put, [{:lost, 504}])

      assert {:ok, _written} = move(%{summary: "Renamed"})
      assert shown(server) == series(@starts, "Renamed")
    end

    test "a stored one made again does no harm", %{server: server} do
      CalDAVServer.script(server, :put, [{:stored, 504}])

      assert {:ok, _written} = move(%{summary: "Renamed"})
      assert shown(server) == series(@starts, "Renamed")
    end

    test "with no answer to the second attempt either, it is unconfirmed", %{server: server} do
      CalDAVServer.script(server, :put, [{:stored, 504}, {:stored, 504}])

      assert move(%{summary: "Renamed"}) == {:error, {:unconfirmed, :service_unavailable}}
    end
  end

  describe "one occurrence" do
    test "an edit stored but answered 504 is there once", %{server: server} do
      CalDAVServer.script(server, :put, [{:stored, 504}])

      assert {:ok, %{document: _document}} =
               Events.update_occurrence(
                 @client,
                 "/cal/",
                 occurrence(%{summary: "Renamed"}),
                 opts()
               )

      overrides =
        server
        |> CalDAVServer.document(@href)
        |> LineFolder.unfold_lines()
        |> Enum.count(&String.starts_with?(&1, "RECURRENCE-ID"))

      assert overrides == 1
    end

    test "a delete stored but answered 504 is not sent again", %{server: server} do
      CalDAVServer.script(server, :put, [{:stored, 504}])

      assert {:ok, %{document: _document}} =
               Events.delete_occurrence(@client, "/cal/", occurrence(%{}), opts())

      assert writes(server) == [{:put, @href}]

      assert "EXDATE;TZID=Europe/Berlin:20260126T100000" in LineFolder.unfold_lines(
               CalDAVServer.document(server, @href)
             )
    end

    test "deleting the last of a resource, stored but answered 504, has deleted it", %{
      server: server
    } do
      override =
        @series
        |> String.replace("RRULE:FREQ=WEEKLY;COUNT=10\r\n", "")
        |> String.replace(
          "DTSTART;TZID=Europe/Berlin:20260105T100000",
          "RECURRENCE-ID;TZID=Europe/Berlin:20260126T100000\r\nDTSTART;TZID=Europe/Berlin:20260126T110000"
        )

      CalDAVServer.store(server, @href, override)
      CalDAVServer.script(server, :delete, [{:stored, 504}])

      assert Events.delete_occurrence(
               @client,
               "/cal/",
               %{occurrence(%{}) | document: nil, etag: nil},
               [missing: :error] ++ opts()
             ) == {:ok, %{document: nil}}

      assert CalDAVServer.hrefs(server) == []
    end
  end

  describe "moving a series to another calendar" do
    defp transfer do
      source = %{href: @href, document: @series, etag: "\"etag-1\""}
      SeriesWrites.move_series(@client, @client, source, "/other/", opts())
    end

    test "an original deleted but answered 504 is not reported as left behind", %{server: server} do
      CalDAVServer.script(server, :delete, [{:stored, 504}])

      assert {:ok, %{source: :removed, href: href}} = transfer()
      assert CalDAVServer.hrefs(server) == [href]
    end

    test "an original still there after a 504 is reported as left behind", %{server: server} do
      CalDAVServer.script(server, :delete, [{:lost, 504}])

      assert {:ok, %{source: :left_behind, href: href}} = transfer()
      assert CalDAVServer.hrefs(server) == Enum.sort([@href, href])
    end

    test "a copy that may still be stored is not made on, and the original stays", %{
      server: server
    } do
      CalDAVServer.script(server, :put, [{:held, 504}])

      assert transfer() == {:error, {:unconfirmed, :service_unavailable}}
      assert CalDAVServer.hrefs(server) == [@href]
    end

    test "a copy stored but answered 504 carries on the move", %{server: server} do
      CalDAVServer.script(server, :put, [{:stored, 504}])

      assert {:ok, %{source: :removed, href: href}} = transfer()
      assert CalDAVServer.hrefs(server) == [href]
    end
  end
end
