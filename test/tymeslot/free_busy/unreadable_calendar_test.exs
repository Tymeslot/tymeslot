defmodule Tymeslot.FreeBusy.UnreadableCalendarTest do
  @moduledoc """
  What the published feed answers while one of the host's Outlook calendars
  the event cache does not hold cannot be read: a subscriber replaces what it
  holds with that answer, so busy time must never go missing from it unseen.
  """
  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :availability
  @moduletag :capture_log

  import Mox
  import Tymeslot.Test.ClockHelpers

  alias Ecto.Changeset
  alias Tymeslot.FreeBusy
  alias Tymeslot.Integrations.Calendar.AccountCleanup
  alias Tymeslot.Integrations.Calendar.Blocking
  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Integrations.Calendar.Deletion
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarFeed
  alias Tymeslot.Integrations.Calendar.Outlook.LastReads
  alias Tymeslot.Integrations.Calendar.Outlook.UncachedCalendars
  alias Tymeslot.Integrations.Calendar.Runtime.EventFetcher
  alias Tymeslot.Integrations.Calendar.Selection
  alias Tymeslot.Test.LogCapture

  @now ~U[2030-06-01 00:00:00Z]
  @default "20300603T090000Z/20300603T100000Z"
  @pat "20300603T110000Z/20300603T120000Z"
  @moved "20300603T150000Z/20300603T160000Z"
  @unread {:error, {:retry_after, 120}}
  @timeout {:error, :timeout, "Request timed out"}

  setup :verify_on_exit!

  setup do
    profile = insert(:profile, timezone: "Etc/UTC")

    integration =
      insert(:calendar_integration,
        user: profile.user,
        provider: "outlook",
        calendar_list: [
          %{id: "AAMk-default", primary: true, selected: true},
          %{id: "AAMk-pat", selected: true}
        ]
      )

    insert(:provider_calendar_event,
      calendar_integration: integration,
      provider: "outlook",
      provider_calendar_id: "AAMk-default",
      start_at: ~U[2030-06-03 09:00:00Z],
      end_at: ~U[2030-06-03 10:00:00Z]
    )

    %{profile: profile, integration: integration, calendar: {integration.id, "AAMk-pat"}}
  end

  defp graph(answer) do
    test_pid = self()

    stub(OutlookCalendarAPIMock, :list_events, fn _integration, "AAMk-pat", _from, _to ->
      send(test_pid, :asked)
      if is_function(answer), do: answer.(), else: answer
    end)
  end

  defp pats_meeting(attrs \\ %{}),
    do:
      Map.merge(
        %{
          "id" => "pat-1",
          "iCalUId" => "ical-pat-1",
          "subject" => "Salary review",
          "showAs" => "busy",
          "start" => %{"dateTime" => "2030-06-03T11:00:00", "timeZone" => "UTC"},
          "end" => %{"dateTime" => "2030-06-03T12:00:00", "timeZone" => "UTC"}
        },
        attrs
      )

  defp times_asked(count \\ 0) do
    receive do
      :asked -> times_asked(count + 1)
    after
      0 -> count
    end
  end

  defp published(profile, now \\ @now) do
    with {:ok, feed} <- FreeBusy.feed(profile, now: now) do
      ~r/FREEBUSY;FBTYPE=BUSY:(\S+)/
      |> Regex.scan(feed, capture: :all_but_first)
      |> List.flatten()
      |> Enum.sort()
    end
  end

  # What is kept is kept until a monotonic time, which no test clock moves.
  defp run_out(kind, calendar) do
    past = System.monotonic_time(:millisecond) - 1
    assert :ets.update_element(:outlook_last_reads, {kind, calendar}, {3, past})
  end

  # Reads Pat's calendar once, then lets the time pass until it is asked again.
  defp read_before(profile, calendar) do
    graph({:ok, [pats_meeting()]})
    assert published(profile) == [@default, @pat]
    run_out(:outcome, calendar)
    times_asked()
  end

  # As if the calendar had been read live `hours` ago.
  defp read_hours_ago(calendar, hours) do
    [{key, {window, times, read_at}, _expires_at}] =
      :ets.lookup(:outlook_last_reads, {:times, calendar})

    read = {window, times, DateTime.add(read_at, -hours, :hour)}
    assert :ets.update_element(:outlook_last_reads, key, {2, read})
  end

  defp trip_breaker do
    for _attempt <- 1..CalendarCircuitBreaker.get_config(:outlook).failure_threshold,
        do: CalendarCircuitBreaker.call(:outlook, fn -> {:provider_error, :down} end)

    # Outcomes are recorded by cast; the reply comes once all are counted.
    assert %{status: :open} = CalendarCircuitBreaker.status(:outlook)
  end

  describe "a failure that may pass" do
    for {name, answer} <- [
          {"a timeout", {:error, :timeout, "Request timed out"}},
          {"a rate limit", {:error, :rate_limited, "retry_after:60"}},
          {"a server error", {:error, :server_error, "Bad gateway"}},
          {"a lost connection", {:error, :network_error, "Connection refused"}}
        ] do
      @answer answer

      test "#{name} leaves the times last read in the feed", ctx do
        read_before(ctx.profile, ctx.calendar)
        graph(@answer)

        assert published(ctx.profile) == [@default, @pat]
        assert times_asked() == 1
      end

      test "#{name} with nothing read before is no answer at all", ctx do
        graph(@answer)

        assert published(ctx.profile) == @unread
      end
    end

    test "a read that is stopped counts as one", ctx do
      graph(fn -> Process.exit(self(), :kill) end)

      assert published(ctx.profile) == @unread
      assert published(ctx.profile) == @unread
      assert times_asked() == 1
    end

    test "an open circuit breaker leaves the times last read, and asks nothing", ctx do
      read_before(ctx.profile, ctx.calendar)
      trip_breaker()

      assert published(ctx.profile) == [@default, @pat]
      assert times_asked() == 0
    end

    test "an open circuit breaker with nothing read before is no answer at all", ctx do
      graph({:ok, []})
      trip_breaker()

      assert published(ctx.profile) == @unread
      assert times_asked() == 0
    end

    test "times read a day ago are too old", ctx do
      read_before(ctx.profile, ctx.calendar)
      run_out(:times, ctx.calendar)
      graph(@timeout)

      assert published(ctx.profile) == @unread
    end

    test "times are used for a day of the moving window, and not where they end", ctx do
      read_before(ctx.profile, ctx.calendar)
      graph(@timeout)

      assert published(ctx.profile, DateTime.add(@now, 24, :hour)) == [@default, @pat]
      assert published(ctx.profile, DateTime.add(@now, 25, :hour)) == @unread
    end

    test "that lasts a day takes the calendar out of the feed, not the feed away", ctx do
      graph(@timeout)

      freeze_clock(@now)
      assert published(ctx.profile) == @unread

      freeze_clock(DateTime.add(@now, 23, :hour))
      assert published(ctx.profile) == @unread

      assert left_out(ctx.integration) == []

      freeze_clock(DateTime.add(@now, 24, :hour))

      LogCapture.attach(scope: :test)
      assert published(ctx.profile) == [@default]
      assert published(ctx.profile) == [@default]
      assert left_out_logs() == 1
      assert left_out(ctx.integration) == ["AAMk-pat"]

      # Not even a restart, which forgets since when, brings the 503 back.
      LastReads.forget(ctx.integration.id)
      assert published(ctx.profile) == [@default]

      # A read that succeeds starts the day afresh.
      run_out(:outcome, ctx.calendar)
      read_before(ctx.profile, ctx.calendar)
      assert left_out(ctx.integration) == []
      run_out(:times, ctx.calendar)
      graph(@timeout)
      assert published(ctx.profile) == @unread
    end
  end

  defp left_out(integration),
    do: integration |> Repo.reload!() |> UncachedCalendars.left_out() |> Enum.map(& &1.id)

  defp left_out_logs(count \\ 0) do
    receive do
      {:captured_log, %{msg: {:string, message}}} ->
        left_out_logs(if(to_string(message) =~ "left out of the", do: count + 1, else: count))
    after
      0 -> count
    end
  end

  test "a feed switched off forgets what it read and could not read", ctx do
    read_before(ctx.profile, ctx.calendar)
    {:ok, profile} = FreeBusy.enable_feed(ctx.profile)
    CalendarFeed.mark_left_out(ctx.integration, "AAMk-pat")
    assert left_out(ctx.integration) == ["AAMk-pat"]

    # A paused connection is resumed without its feed being read first.
    ctx.integration |> Changeset.change(is_active: false) |> Repo.update!()

    {:ok, _profile} = FreeBusy.disable_feed(profile)

    assert left_out(ctx.integration) == []
    assert LastReads.times(ctx.calendar, {@now, DateTime.add(@now, 1, :day)}) == :none
  end

  describe "a calendar the provider refuses" do
    test "is left out, with the times last read of it", ctx do
      read_before(ctx.profile, ctx.calendar)
      graph({:error, :not_found, "The specified object was not found."})
      assert published(ctx.profile) == [@default]

      # Nor do they come back with a failure that may pass.
      run_out(:outcome, ctx.calendar)
      graph(@timeout)
      assert published(ctx.profile) == @unread
    end
  end

  describe "a calendar whose sync cached it before its reads failed" do
    setup ctx do
      insert(:provider_calendar_event,
        calendar_integration: ctx.integration,
        provider: "outlook",
        provider_calendar_id: "AAMk-pat",
        start_at: ~U[2030-06-03 11:00:00Z],
        end_at: ~U[2030-06-03 12:00:00Z]
      )

      graph(@timeout)
      :ok
    end

    defp failing_since(integration, hours_ago) do
      since =
        DateTime.utc_now(:second) |> DateTime.add(-hours_ago, :hour) |> DateTime.to_iso8601()

      integration
      |> Changeset.change(
        graph_calendar_feeds: %{
          "AAMk-pat" => %{
            "delta_link" => "https://graph.example/delta",
            "bootstrapped_at" => "2030-01-01T00:00:00Z",
            "failed_at" => since,
            "failures" => 1,
            "failing_since" => since
          }
        }
      )
      |> Repo.update!()
    end

    test "is published from those rows for a day", ctx do
      failing_since(ctx.integration, 23)

      assert published(ctx.profile) == [@default, @pat]
    end

    test "is published from them alone when the sync followed the last live read", ctx do
      graph(
        {:ok,
         [
           pats_meeting(%{
             "start" => %{"dateTime" => "2030-06-03T15:00:00", "timeZone" => "UTC"},
             "end" => %{"dateTime" => "2030-06-03T16:00:00", "timeZone" => "UTC"}
           })
         ]}
      )

      assert @moved in published(ctx.profile)
      run_out(:outcome, ctx.calendar)
      read_hours_ago(ctx.calendar, 3)
      graph(@timeout)

      # The meeting was moved, a sync cached it, and its reads fail since.
      failing_since(ctx.integration, 2)
      assert published(ctx.profile) == [@default, @pat]
    end

    test "is unknown once they are older", ctx do
      failing_since(ctx.integration, 24)

      assert published(ctx.profile) == @unread
    end
  end

  describe "the cached rows of a calendar whose sync fails" do
    setup ctx do
      row =
        insert(:provider_calendar_event,
          calendar_integration: ctx.integration,
          provider: "outlook",
          provider_calendar_id: "AAMk-pat",
          start_at: ~U[2030-06-03 11:00:00Z],
          end_at: ~U[2030-06-03 12:00:00Z]
        )

      failing_since(ctx.integration, 1)
      %{row: row}
    end

    defp moved_meeting,
      do:
        pats_meeting(%{
          "start" => %{"dateTime" => "2030-06-03T15:00:00", "timeZone" => "UTC"},
          "end" => %{"dateTime" => "2030-06-03T16:00:00", "timeZone" => "UTC"}
        })

    test "give way to a live read, and to what is kept of it", ctx do
      graph({:ok, [moved_meeting()]})
      assert published(ctx.profile) == [@default, @moved]

      run_out(:outcome, ctx.calendar)
      graph(@timeout)
      assert published(ctx.profile) == [@default, @moved]
    end

    test "are left out once the calendar is gone", ctx do
      graph({:error, :not_found, "The specified object was not found."})

      assert published(ctx.profile) == [@default]
    end

    test "stand while the calendar is refused, when the booking page offers no times", ctx do
      stub(OutlookCalendarAPIMock, :list_events, fn
        _integration, "AAMk-pat", _from, _to -> {:error, :forbidden, "Access is denied."}
        _integration, "AAMk-default", _from, _to -> {:ok, []}
      end)

      assert published(ctx.profile) == [@default, @pat]

      assert {:error, _reason} =
               EventFetcher.get_events_for_range_fresh(
                 ctx.profile.user_id,
                 @now,
                 DateTime.add(@now, 7, :day)
               )
    end

    for {name, change} <- [
          {"written since the read", quote(do: [updated_at: ~U[2100-01-01 00:00:00.000000Z]])},
          {"with a change still to be sent", quote(do: [sync_state: "pending"])}
        ] do
      test "stand when #{name}", ctx do
        ctx.row |> Changeset.change(unquote(change)) |> Repo.update!()
        graph({:ok, []})

        assert published(ctx.profile) == [@default, @pat]
      end
    end

    test "stand for the copy of the meeting another blocking calendar holds", ctx do
      own = %{id: "AAMk-own", selected: true}
      feeds = Repo.reload!(ctx.integration).graph_calendar_feeds

      own_feed = %{
        "delta_link" => "https://graph.example/own",
        "yielded" => %{ctx.row.uid => "own-copy"}
      }

      ctx.integration
      |> Repo.reload!()
      |> Changeset.change(
        calendar_list: ctx.integration.calendar_list ++ [own],
        graph_calendar_feeds: Map.put(feeds, "AAMk-own", own_feed)
      )
      |> Repo.update!()

      graph({:ok, []})
      assert published(ctx.profile) == [@default, @pat]
    end
  end

  describe "asking for the feed again and again" do
    test "asks for the calendar once", ctx do
      graph({:ok, [pats_meeting()]})

      for _request <- 1..5, do: assert(published(ctx.profile) == [@default, @pat])
      assert times_asked() == 1

      run_out(:outcome, ctx.calendar)
      graph(@timeout)

      for _request <- 1..5, do: assert(published(ctx.profile) == [@default, @pat])
      assert times_asked() == 1
    end

    test "at the same moment asks for the calendar once", ctx do
      test_pid = self()

      graph(fn ->
        send(test_pid, {:reading, self()})

        receive do
          :answer -> {:ok, [pats_meeting()]}
        end
      end)

      requests = for _request <- 1..4, do: Task.async(fn -> published(ctx.profile) end)

      assert_receive {:reading, reader}, 1_000
      refute_receive {:reading, _another}, 50
      send(reader, :answer)

      assert Task.await_many(requests) == List.duplicate([@default, @pat], 4)
      assert times_asked() == 1
    end
  end

  describe "requests that began in different seconds" do
    test "share a read the later of them made", ctx do
      graph({:ok, [pats_meeting()]})

      assert published(ctx.profile, DateTime.add(@now, 5, :second)) == [@default, @pat]
      assert published(ctx.profile, @now) == [@default, @pat]
      assert times_asked() == 1
    end
  end

  describe "what is kept of a calendar" do
    test "is its busy times alone, merged", ctx do
      graph(
        {:ok,
         [
           pats_meeting(),
           pats_meeting(%{
             "id" => "pat-2",
             "iCalUId" => "ical-pat-2",
             "start" => %{"dateTime" => "2030-06-03T11:30:00", "timeZone" => "UTC"},
             "end" => %{"dateTime" => "2030-06-03T13:00:00", "timeZone" => "UTC"}
           }),
           pats_meeting(%{"id" => "pat-3", "iCalUId" => "ical-pat-3", "showAs" => "free"})
         ]}
      )

      published(ctx.profile)

      assert [{_key, {_window, kept, _read_at}, _expires_at}] =
               :ets.lookup(:outlook_last_reads, {:times, ctx.calendar})

      assert kept == [
               {DateTime.to_unix(~U[2030-06-03 11:00:00Z]),
                DateTime.to_unix(~U[2030-06-03 13:00:00Z])}
             ]
    end

    test "leaves out the copy of a booking, which may be cancelled meanwhile", ctx do
      booking =
        insert(:meeting,
          organizer_user: ctx.profile.user,
          organizer_user_id: ctx.profile.user_id,
          status: :confirmed,
          start_time: ~U[2030-06-03 11:00:00Z],
          end_time: ~U[2030-06-03 12:00:00Z],
          provider_event_id: "pat-1"
        )

      read_before(ctx.profile, ctx.calendar)
      graph(@timeout)
      booking |> Changeset.change(status: :cancelled) |> Repo.update!()

      assert published(ctx.profile) == [@default]
    end

    test "says nothing to the dashboard, which reads the cache alone", ctx do
      read_before(ctx.profile, ctx.calendar)

      assert [{from, _to}] =
               FreeBusy.busy_intervals(ctx.profile, @now, DateTime.add(@now, 30, :day))

      assert DateTime.compare(from, ~U[2030-06-03 09:00:00Z]) == :eq
    end

    for {name, forget} <- [
          {"set not to block", quote(do: &Blocking.set(&1, "AAMk-pat", false))},
          {"deselected", quote(do: &Blocking.set_state(&1, "AAMk-pat", :off))},
          {"found gone", quote(do: &Selection.deselect_missing(&1, ["AAMk-pat"]))},
          {"disconnected",
           quote(do: &Deletion.delete_with_primary_reassignment(&1.user_id, &1.id))},
          {"deleted with its account", quote(do: &AccountCleanup.run(&1.user_id))}
        ] do
      test "is forgotten once the calendar is #{name}", ctx do
        read_before(ctx.profile, ctx.calendar)
        window = {@now, DateTime.add(@now, 1, :day)}
        other = {-ctx.integration.id, "AAMk-pat"}
        LastReads.keep_times(other, window, [], @now)
        assert {:ok, _times, _read_at} = LastReads.times(ctx.calendar, window)

        unquote(forget).(ctx.integration)

        assert LastReads.times(ctx.calendar, window) == :none
        assert LastReads.times(other, window) == {:ok, [], @now}
      end
    end

    test "stays while the calendar goes on blocking", ctx do
      read_before(ctx.profile, ctx.calendar)

      {:ok, _updated} = Selection.deselect_missing(ctx.integration, ["another"])

      assert {:ok, [_pat], _read_at} =
               LastReads.times(ctx.calendar, {@now, DateTime.add(@now, 7, :day)})
    end
  end
end
