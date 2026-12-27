defmodule Tymeslot.Integrations.Calendar.LargeReadsTest do
  # async: false because the turn is one for the whole node: a large document
  # read by a test running beside these would take it from them.
  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integration
  @moduletag sync: :global_state
  @moduletag :capture_log

  import Tymeslot.CalDAVMissingBookingHelpers,
    only: [cached_uids: 1, integration: 1, serve: 1, sync: 1, tokens: 1]

  import Tymeslot.CalDAVSyncTestFixtures, only: [path1: 0, path2: 0, series_ical: 3]
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.ExternalCalendarHelpers

  alias Ecto.Changeset
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Integrations.Calendar.LargeReads
  alias Tymeslot.Integrations.Shared.Lock
  alias Tymeslot.Test.CalDAVAccountStub
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.Workers.SyncCalDavCalendarWorker

  @slot {:ical_parser, :large_document}
  @large String.duplicate("x", 1_000_001)

  describe "run/2" do
    test "has large content wait for its turn, and gives up when that does not come" do
      with_scoped_config(:tymeslot, :ical_large_document_wait_ms, 0)

      while_slot_is_held(fn ->
        assert LargeReads.run(@large, fn -> :read end) == {:error, :busy}
        assert LargeReads.run(series(21), fn -> :read end) == {:error, :busy}
      end)
    end

    test "does not hold up content that costs little" do
      with_scoped_config(:tymeslot, :ical_large_document_wait_ms, 0)
      one_offs = List.duplicate(%{recurrence_rule: nil}, 5_000)

      while_slot_is_held(fn ->
        assert LargeReads.run("a document", fn -> :read end) == :read
        assert LargeReads.run(series(20) ++ one_offs, fn -> :read end) == :read
      end)
    end

    test "takes a read within a read as part of it" do
      assert LargeReads.run(@large, fn -> LargeReads.run(series(21), fn -> holds_slot?() end) end)

      # The turn is given up without waiting for the lock manager to note it.
      :sys.get_state(Lock)
      refute holds_slot?()
    end

    test "gives up its turn when the read fails" do
      assert_raise RuntimeError, fn -> LargeReads.run(@large, fn -> raise "unreadable" end) end

      assert LargeReads.run(@large, &holds_slot?/0)
    end
  end

  describe "a subscribed feed" do
    setup do
      host = external_calendar_host(timezone: "Etc/UTC")
      %{integration: connect_calendar(host, :feed, document(1))}
    end

    test "of many series waits for its turn, one of few does not", %{integration: integration} do
      with_scoped_config(:tymeslot, :ical_large_document_wait_ms, 0)

      while_slot_is_held(fn ->
        serve_calendar(:feed, document(21))
        assert {:snooze, 60} = sync_feed(integration)
        assert Repo.reload!(integration).sync_error == nil

        serve_calendar(:feed, document(20))
        assert :ok = sync_feed(integration)
      end)
    end

    # Either could take minutes, with every other large calendar waiting.
    test "holds up no other while it is downloaded or written", %{integration: integration} do
      test_pid = self()

      ReqTest.stub(:tymeslot_http, fn conn ->
        send(test_pid, {:downloading, holds_slot?()})

        conn
        |> Conn.put_resp_header("content-type", "text/calendar")
        |> Conn.send_resp(200, document(21, @large))
      end)

      TelemetryCapture.attach_handler([[:tymeslot, :repo, :query]], fn _event, _times, query ->
        if match?(%{source: "provider_calendar_events", query: "INSERT" <> _rest}, query),
          do: send(test_pid, {:writing, holds_slot?()})
      end)

      assert :ok = sync_feed(integration)

      assert_received {:downloading, false}
      assert_received {:writing, false}
      refute_received {:downloading, true}
      refute_received {:writing, true}
    end
  end

  describe "a CalDAV calendar" do
    for {name, tier, token} <- [{"a full listing", 2, "ctag-1"}, {"a delta", 1, "token-1"}] do
      test "of many series in #{name} waits for its turn, with nothing held against it" do
        with_scoped_config(:tymeslot, :ical_large_document_wait_ms, 0)
        host = external_calendar_host(timezone: "Etc/UTC")

        integration =
          host
          |> connect_calendar(:caldav, [])
          |> Changeset.change(
            caldav_sync_tier: unquote(tier),
            caldav_sync_tokens: %{caldav_path() => unquote(token)},
            caldav_sync_timezone: "Etc/UTC",
            last_full_sync_at: DateTime.utc_now(:second)
          )
          |> Repo.update!()

        resources = [{caldav_path() <> "all.ics", document(21)}]

        ReqTest.stub(
          :tymeslot_http,
          &CalDAVAccountStub.serve(&1, %{
            calendars: [caldav_path()],
            resources: %{caldav_path() => resources},
            tokens: %{caldav_path() => "next"},
            deltas: %{caldav_path() => %{changed: resources, deleted: []}}
          })
        )

        sync = fn ->
          perform_job(SyncCalDavCalendarWorker, %{"calendar_integration_id" => integration.id})
        end

        assert {:snooze, 60} = while_slot_is_held(sync)

        waiting = Repo.reload!(integration)
        assert waiting.sync_error == nil
        assert waiting.caldav_sync_tokens == %{caldav_path() => unquote(token)}

        assert :ok = sync.()
        assert Repo.reload!(integration).caldav_sync_tokens == %{caldav_path() => "next"}
      end
    end

    test "asked for many series another one lost keeps them while its turn does not come" do
      with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
      with_scoped_config(:tymeslot, :req_test_plug, {ReqTest, :tymeslot_http})
      with_scoped_config(:tymeslot, :ical_large_document_wait_ms, 0)

      integration = integration(1)
      start_at = DateTime.add(DateTime.utc_now(:second), 30, :day)
      uids = for n <- 1..21, do: "series-#{n}@test"

      held_by = fn path ->
        for uid <- uids,
            do: {"#{path}#{uid}.ics", series_ical(uid, start_at, "FREQ=WEEKLY;COUNT=3")}
      end

      serve(%{deltas: %{path1() => %{changed: held_by.(path1())}}})
      assert :ok = sync(integration)
      cached = cached_uids(integration)
      assert length(cached) == 2 + 21 * 3
      tokens = tokens(integration)

      serve(%{
        resources: %{path2() => held_by.(path2())},
        deltas: %{path1() => %{deleted: Enum.map(held_by.(path1()), &elem(&1, 0))}},
        tokens: %{path1() => "newer", path2() => "newer"}
      })

      assert {:snooze, _wait} = while_slot_is_held(fn -> sync(integration) end)
      assert cached_uids(integration) == cached
      assert tokens(integration)[path1()] == tokens[path1()]

      assert :ok = sync(integration)
      assert cached_uids(integration) == cached
      assert tokens(integration)[path1()] == "newer"
    end
  end

  defp while_slot_is_held(fun) do
    parent = self()

    holder =
      spawn_link(fn ->
        Lock.with_lock(
          @slot,
          fn ->
            send(parent, :held)
            receive do: (:release -> :ok)
          end,
          mode: :blocking
        )
      end)

    assert_receive :held, 5_000
    result = fun.()
    send(holder, :release)
    result
  end

  # Whether the calling process holds the slot, whoever else may want it.
  defp holds_slot?,
    do:
      match?(
        [{@slot, _since, pid}] when pid == self(),
        :ets.lookup(:integration_operation_locks, @slot)
      )

  defp series(count), do: List.duplicate(%{recurrence_rule: "FREQ=DAILY"}, count)

  defp document(count, said \\ "") do
    events =
      for n <- 1..count do
        [
          "BEGIN:VEVENT",
          "UID:monthly-#{n}",
          "DTSTART:20260105T090000Z",
          "DURATION:PT30M",
          "RRULE:FREQ=MONTHLY",
          "END:VEVENT"
        ]
      end

    Enum.join(
      ["BEGIN:VCALENDAR", "VERSION:2.0", "X-WR-CALDESC:" <> said] ++
        List.flatten(events) ++ ["END:VCALENDAR"],
      "\r\n"
    )
  end
end
