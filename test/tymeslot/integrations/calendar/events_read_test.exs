defmodule Tymeslot.Integrations.Calendar.EventsReadTest do
  use ExUnit.Case, async: true
  @moduletag :integrations

  alias Tymeslot.Integrations.Calendar.Runtime.EventsRead
  alias Tymeslot.Integrations.Calendar.Shared.FetchAggregate.Outcome
  alias Tymeslot.Test.LogCapture

  @base_time ~U[2024-01-01 12:00:00Z]

  defmodule SuccessfulProvider do
    @spec list_events(any(), keyword()) :: {:ok, list(map())}
    def list_events(_client, _opts) do
      now = ~U[2024-01-01 12:00:00Z]

      {:ok,
       [
         %{
           uid: "event-1",
           summary: "Meeting 1",
           start_time: now,
           end_time: DateTime.add(now, 3600, :second)
         },
         %{
           uid: "event-2",
           summary: "Meeting 2",
           start_time: DateTime.add(now, 7200, :second),
           end_time: DateTime.add(now, 10_800, :second)
         }
       ]}
    end

    @spec convert_events([map()]) :: [map()]

    def convert_events(events), do: events
  end

  # Simulates a provider that fails on narrow range queries but succeeds on wide-range
  # (fallback) queries — distinguished by the range duration in opts.
  defmodule FallbackProvider do
    @wide_range_days 300

    @spec list_events(any(), keyword()) ::
            {:ok, list(map())} | {:error, :forced_failure}
    def list_events(_client, opts) do
      start_time = opts[:start_time]
      end_time = opts[:end_time]

      range_days =
        if start_time && end_time do
          DateTime.diff(end_time, start_time, :day)
        else
          0
        end

      if range_days >= @wide_range_days do
        now = ~U[2024-01-01 12:00:00Z]
        early = DateTime.add(now, -86_400, :second)

        {:ok,
         [
           %{uid: "keep", start_time: now, end_time: DateTime.add(now, 3600, :second)},
           %{uid: "filtered", start_time: early, end_time: early}
         ]}
      else
        {:error, :forced_failure}
      end
    end

    @spec convert_events([map()]) :: [map()]

    def convert_events(events), do: events
  end

  defmodule ErroringProvider do
    @spec list_events(any(), keyword()) :: {:error, :fail}
    def list_events(_client, _opts), do: {:error, :fail}

    @spec convert_events([map()]) :: [map()]

    def convert_events(events), do: events
  end

  # Simulates a Google/Outlook provider whose own multi-calendar fetch
  # (MultiCalendarFetch) hard-failed on at least one selected calendar, on
  # both the narrow and wide-range call — used to prove the wide-range
  # fallback is never attempted in this case (see the module attribute
  # counter). Uses the process dictionary rather than an Agent because
  # `fetch_events_with_fallback/3` runs both calls synchronously in the
  # calling test process.
  defmodule DegradedAggregateProvider do
    @spec list_events(any(), keyword()) :: {:error, Outcome.t()}
    def list_events(_client, _opts) do
      Process.put(:degraded_aggregate_provider_calls, calls() + 1)

      {:error,
       %Outcome{
         events: [],
         attempted: 3,
         succeeded: 2,
         failed: [%{source: "cal-x", reason: :timeout}]
       }}
    end

    @spec calls() :: non_neg_integer()
    def calls, do: Process.get(:degraded_aggregate_provider_calls, 0)

    @spec convert_events([map()]) :: [map()]

    def convert_events(events), do: events
  end

  # Simulates a provider whose host's circuit breaker is open. Counts its
  # calls in the process dictionary, as `DegradedAggregateProvider` does.
  defmodule RefusedByBreakerProvider do
    @spec list_events(any(), keyword()) :: {:error, :circuit_open}
    def list_events(_client, _opts) do
      Process.put(:refused_by_breaker_provider_calls, calls() + 1)
      {:error, :circuit_open}
    end

    @spec calls() :: non_neg_integer()
    def calls, do: Process.get(:refused_by_breaker_provider_calls, 0)

    @spec convert_events([map()]) :: [map()]

    def convert_events(events), do: events
  end

  # Fails every read with the client's `:answer`, counting its calls in the
  # process dictionary, as `DegradedAggregateProvider` does.
  defmodule FailingProvider do
    @spec list_events(map(), keyword()) :: term()
    def list_events(client, _opts) do
      Process.put(:failing_provider_calls, calls() + 1)
      client.answer
    end

    @spec calls() :: non_neg_integer()
    def calls, do: Process.get(:failing_provider_calls, 0)

    @spec convert_events([map()]) :: [map()]
    def convert_events(events), do: events
  end

  # Simulates a Google/Outlook provider whose own multi-calendar fetch
  # hard-failed on one selected calendar while another one succeeded, so the
  # `Outcome` carries the succeeded calendar's private event content
  # alongside the failure. Used to prove that content never reaches the log.
  defmodule PartialSuccessAggregateProvider do
    @spec list_events(any(), keyword()) :: {:error, Outcome.t()}
    def list_events(_client, _opts) do
      {:error,
       %Outcome{
         events: [
           %{uid: "private-1", summary: "Therapy appointment with Dr. Confidential"}
         ],
         attempted: 2,
         succeeded: 1,
         failed: [%{source: "cal-broken", reason: :timeout}]
       }}
    end

    @spec convert_events([map()]) :: [map()]

    def convert_events(events), do: events
  end

  # Simulates the edge case where every selected calendar was confirmed
  # absent (404, deleted on the provider side) rather than hard-failed: no
  # successes and no failures. Unlike `DegradedAggregateProvider`, this is
  # not a "don't bother retrying" signal, so the wide-range fallback still
  # runs — and here it succeeds.
  defmodule AbsentOnlyProvider do
    @wide_range_days 300

    @spec list_events(any(), keyword()) :: {:ok, list(map())} | {:error, Outcome.t()}
    def list_events(_client, opts) do
      start_time = opts[:start_time]
      end_time = opts[:end_time]

      range_days =
        if start_time && end_time do
          DateTime.diff(end_time, start_time, :day)
        else
          0
        end

      if range_days >= @wide_range_days do
        now = ~U[2024-01-01 12:00:00Z]
        {:ok, [%{uid: "wide-range-event", start_time: now, end_time: DateTime.add(now, 3600)}]}
      else
        {:error, %Outcome{events: [], attempted: 1, succeeded: 0, failed: []}}
      end
    end

    @spec convert_events([map()]) :: [map()]

    def convert_events(events), do: events
  end

  # Simulates a provider that fails on narrow range queries but succeeds on wide-range
  # (fallback) queries — returns partial events with missing fields on wide range.
  defmodule PartialEventsProvider do
    @wide_range_days 300

    @spec list_events(any(), keyword()) ::
            {:ok, list(map())} | {:error, :trigger_fallback}
    def list_events(_client, opts) do
      start_time = opts[:start_time]
      end_time = opts[:end_time]

      range_days =
        if start_time && end_time do
          DateTime.diff(end_time, start_time, :day)
        else
          0
        end

      if range_days >= @wide_range_days do
        now = ~U[2024-01-01 12:00:00Z]

        {:ok,
         [
           # Event with all required fields
           %{
             uid: "complete-event",
             start_time: now,
             end_time: DateTime.add(now, 3600, :second)
           },
           # Event missing start_time (should be filtered out in fallback)
           %{uid: "incomplete-1", end_time: DateTime.add(now, 3600, :second)},
           # Event missing end_time (should be filtered out in fallback)
           %{uid: "incomplete-2", start_time: now}
         ]}
      else
        {:error, :trigger_fallback}
      end
    end

    @spec convert_events([map()]) :: [map()]

    def convert_events(events), do: events
  end

  # Simulates a provider that fails on narrow range queries but succeeds on wide-range
  # (fallback) queries — returns events with various overlap scenarios on wide range.
  defmodule OverlapProvider do
    @wide_range_days 300

    @spec list_events(any(), keyword()) ::
            {:ok, list(map())} | {:error, :fallback}
    def list_events(_client, opts) do
      start_time = opts[:start_time]
      end_time = opts[:end_time]

      range_days =
        if start_time && end_time do
          DateTime.diff(end_time, start_time, :day)
        else
          0
        end

      if range_days >= @wide_range_days do
        now = ~U[2024-01-01 12:00:00Z]

        {:ok,
         [
           # Ends exactly at start_time (should be excluded if exclusive)
           %{uid: "ends-at-start", start_time: DateTime.add(now, -3600), end_time: now},
           # Overlaps start boundary
           %{
             uid: "overlaps-start",
             start_time: DateTime.add(now, -1800),
             end_time: DateTime.add(now, 1800)
           },
           # Fully inside
           %{
             uid: "fully-inside",
             start_time: DateTime.add(now, 1800),
             end_time: DateTime.add(now, 3600)
           },
           # Overlaps end boundary
           %{
             uid: "overlaps-end",
             start_time: DateTime.add(now, 5400),
             end_time: DateTime.add(now, 9000)
           },
           # Starts exactly at end_time (should be excluded)
           %{
             uid: "starts-at-end",
             start_time: DateTime.add(now, 7200),
             end_time: DateTime.add(now, 10_800)
           }
         ]}
      else
        {:error, :fallback}
      end
    end

    @spec convert_events([map()]) :: [map()]

    def convert_events(events), do: events
  end

  describe "fetch_events_with_fallback/3" do
    test "successfully fetches events when range query works" do
      adapter_client = %{
        provider_type: :fake,
        provider_module: SuccessfulProvider,
        client: %{calendar_path: "/cal/success"}
      }

      start_dt = DateTime.add(@base_time, -3600, :second)
      end_dt = DateTime.add(@base_time, 7200, :second)

      assert {:ok, events, "/cal/success"} =
               EventsRead.fetch_events_with_fallback(adapter_client, start_dt, end_dt)

      assert length(events) == 2
      assert Enum.map(events, & &1.uid) == ["event-1", "event-2"]
    end

    test "uses full list fallback when range fetch fails and filters by range" do
      adapter_client = %{
        provider_type: :fake,
        provider_module: FallbackProvider,
        client: %{calendar_path: "/cal/a"}
      }

      start_dt = DateTime.add(@base_time, -3600, :second)
      end_dt = DateTime.add(@base_time, 3600, :second)

      assert {:ok, events, "/cal/a"} =
               EventsRead.fetch_events_with_fallback(adapter_client, start_dt, end_dt)

      assert Enum.map(events, & &1.uid) == ["keep"]
    end

    test "returns error when both range fetch and fallback fail" do
      adapter_client = %{
        provider_type: :fake,
        provider_module: ErroringProvider,
        client: %{calendar_path: "/cal/error"}
      }

      start_dt = DateTime.add(@base_time, -3600, :second)
      end_dt = DateTime.add(@base_time, 3600, :second)

      assert {:error, :fail, "/cal/error"} =
               EventsRead.fetch_events_with_fallback(adapter_client, start_dt, end_dt)
    end

    test "skips the wide-range fallback when the primary fetch reports a degraded multi-calendar outcome" do
      adapter_client = %{
        provider_type: :fake,
        provider_module: DegradedAggregateProvider,
        client: %{calendar_path: "/cal/aggregate"}
      }

      start_dt = DateTime.add(@base_time, -3600, :second)
      end_dt = DateTime.add(@base_time, 3600, :second)

      assert {:error, %Outcome{failed: [%{source: "cal-x", reason: :timeout}]}, "/cal/aggregate"} =
               EventsRead.fetch_events_with_fallback(adapter_client, start_dt, end_dt)

      assert DegradedAggregateProvider.calls() == 1
    end

    test "skips the wide-range fallback when the host's breaker refused the read, and stays an error" do
      adapter_client = %{
        provider_type: :fake,
        provider_module: RefusedByBreakerProvider,
        client: %{calendar_path: "/cal/refused"}
      }

      start_dt = DateTime.add(@base_time, -3600, :second)
      end_dt = DateTime.add(@base_time, 3600, :second)

      assert {:error, :circuit_open, "/cal/refused"} =
               EventsRead.fetch_events_with_fallback(adapter_client, start_dt, end_dt)

      assert RefusedByBreakerProvider.calls() == 1
    end

    # Each read of a server that hangs holds the visitor for the whole read
    # budget, and no other range would be answered either.
    for {name, answer, reason} <- [
          {"timeout", {:error, :timeout}, :timeout},
          {"timeout with a message", {:error, :timeout, "timed out"}, {:timeout, "timed out"}},
          {"network error", {:error, :network_error, "refused"}, {:network_error, "refused"}},
          {"unauthorised", {:error, :unauthorized, "no"}, {:unauthorized, "no"}},
          {"not found", {:error, :not_found, "gone"}, {:not_found, "gone"}},
          {"rate limited", {:error, :rate_limited, "wait"}, {:rate_limited, "wait"}},
          {"response too large", {:error, :response_too_large, "big"},
           {:response_too_large, "big"}},
          {"HTTP 403", {:error, {:http_error, 403}}, {:http_error, 403}},
          {"HTTP 429", {:error, {:http_error, 429, "wait"}}, {:http_error, 429, "wait"}}
        ] do
      test "reads once when no other range would do better: #{name}" do
        assert read_failing(unquote(Macro.escape(answer))) ==
                 {{:error, unquote(Macro.escape(reason)), "/cal/failing"}, 1}
      end
    end

    for {name, answer} <- [
          server_error: {:error, :server_error, "Server error"},
          service_unavailable: {:error, :service_unavailable},
          malformed_response: {:error, :malformed_response, "Not XML"},
          http_500: {:error, {:http_error, 500, "boom"}},
          unknown: {:error, :something_new}
        ] do
      test "tries the wide range when the query may be at fault: #{name}" do
        assert {{:error, _reason, "/cal/failing"}, 2} =
                 read_failing(unquote(Macro.escape(answer)))
      end
    end

    test "passes a partial outcome through without logging it again" do
      adapter_client = %{
        provider_type: :fake,
        provider_module: PartialSuccessAggregateProvider,
        client: %{calendar_path: "/cal/partial-success"}
      }

      start_dt = DateTime.add(@base_time, -3600, :second)
      end_dt = DateTime.add(@base_time, 3600, :second)

      LogCapture.attach(scope: :test)

      assert {:error, %Outcome{failed: [%{source: "cal-broken", reason: :timeout}]},
              "/cal/partial-success"} =
               EventsRead.fetch_events_with_fallback(adapter_client, start_dt, end_dt)

      refute_receive {:captured_log, %{msg: {:string, "Failed to fetch from calendar"}}}
    end

    test "still tries the wide-range fallback when the outcome has no hard failures (all sources confirmed absent)" do
      adapter_client = %{
        provider_type: :fake,
        provider_module: AbsentOnlyProvider,
        client: %{calendar_path: "/cal/absent-only"}
      }

      start_dt = DateTime.add(@base_time, -3600, :second)
      end_dt = DateTime.add(@base_time, 3600, :second)

      assert {:ok, events, "/cal/absent-only"} =
               EventsRead.fetch_events_with_fallback(adapter_client, start_dt, end_dt)

      assert Enum.map(events, & &1.uid) == ["wide-range-event"]
    end

    test "filters out events with missing start_time or end_time in fallback" do
      adapter_client = %{
        provider_type: :fake,
        provider_module: PartialEventsProvider,
        client: %{calendar_path: "/cal/partial"}
      }

      start_dt = DateTime.add(@base_time, -3600, :second)
      end_dt = DateTime.add(@base_time, 7200, :second)

      assert {:ok, events, "/cal/partial"} =
               EventsRead.fetch_events_with_fallback(adapter_client, start_dt, end_dt)

      # Only "complete-event" should be returned because fallback filters missing fields
      assert length(events) == 1
      assert hd(events).uid == "complete-event"
    end

    test "includes events that overlap with the time range in fallback mode" do
      adapter_client = %{
        provider_type: :fake,
        provider_module: OverlapProvider,
        client: %{calendar_path: "/cal/overlap"}
      }

      # Range: base_time to base_time + 7200s (2 hours)
      start_dt = @base_time
      end_dt = DateTime.add(@base_time, 7200, :second)

      assert {:ok, events, "/cal/overlap"} =
               EventsRead.fetch_events_with_fallback(adapter_client, start_dt, end_dt)

      uids = Enum.sort(Enum.map(events, & &1.uid))
      assert uids == ["fully-inside", "overlaps-end", "overlaps-start"]
      refute "ends-at-start" in uids
      refute "starts-at-end" in uids
    end

    test "extracts calendar path correctly from nested client structure" do
      adapter_client = %{
        provider_type: :fake,
        provider_module: SuccessfulProvider,
        client: %{calendar_path: "/calendars/user123/home"}
      }

      start_dt = @base_time
      end_dt = DateTime.add(@base_time, 3600, :second)

      assert {:ok, _events, "/calendars/user123/home"} =
               EventsRead.fetch_events_with_fallback(adapter_client, start_dt, end_dt)
    end
  end

  # Provider returning a recurring event (FREQ=DAILY;COUNT=5) starting on Jan 1.
  # The fresh-fetch path must expand this into individual occurrences within the
  # requested range, not return the master event alone.
  defmodule RecurringProvider do
    @spec list_events(any(), keyword()) :: {:ok, list(map())}
    def list_events(_client, _opts) do
      {:ok,
       [
         %{
           uid: "recurring-daily",
           summary: "Daily standup",
           start_time: ~U[2024-01-01 09:45:00Z],
           end_time: ~U[2024-01-01 10:00:00Z],
           recurrence_rule: "FREQ=DAILY;COUNT=5"
         },
         %{
           uid: "one-off",
           summary: "One-off meeting",
           start_time: ~U[2024-01-02 14:00:00Z],
           end_time: ~U[2024-01-02 15:00:00Z]
         }
       ]}
    end

    @spec convert_events([map()]) :: [map()]

    def convert_events(events), do: events
  end

  # Provider returning a recurring event with an EXDATE that should be excluded.
  defmodule RecurringWithExdateProvider do
    @spec list_events(any(), keyword()) :: {:ok, list(map())}
    def list_events(_client, _opts) do
      {:ok,
       [
         %{
           uid: "recurring-with-exdate",
           summary: "Weekday standup",
           start_time: ~U[2024-01-01 09:45:00Z],
           end_time: ~U[2024-01-01 10:00:00Z],
           recurrence_rule: "FREQ=DAILY;COUNT=3",
           exdates: [~U[2024-01-02 09:45:00Z]]
         }
       ]}
    end

    @spec convert_events([map()]) :: [map()]

    def convert_events(events), do: events
  end

  describe "recurring event expansion in fetch_events_with_fallback/3" do
    test "expands recurring events into individual occurrences" do
      adapter_client = %{
        provider_type: :fake,
        provider_module: RecurringProvider,
        client: %{calendar_path: "/cal/recurring"}
      }

      # Range covers Jan 1-5 (all 5 occurrences of the daily event)
      start_dt = ~U[2024-01-01 00:00:00Z]
      end_dt = ~U[2024-01-06 00:00:00Z]

      assert {:ok, events, "/cal/recurring"} =
               EventsRead.fetch_events_with_fallback(adapter_client, start_dt, end_dt)

      # Should have 5 expanded occurrences + 1 one-off = 6 events
      assert length(events) == 6

      recurring_events = Enum.filter(events, &(&1.uid == "recurring-daily"))
      assert length(recurring_events) == 5

      # Each occurrence should have the correct start/end times shifted by day
      start_times =
        recurring_events
        |> Enum.map(& &1.start_time)
        |> Enum.sort(DateTime)

      assert start_times == [
               ~U[2024-01-01 09:45:00Z],
               ~U[2024-01-02 09:45:00Z],
               ~U[2024-01-03 09:45:00Z],
               ~U[2024-01-04 09:45:00Z],
               ~U[2024-01-05 09:45:00Z]
             ]

      # One-off event should be unchanged
      assert Enum.any?(events, &(&1.uid == "one-off"))
    end

    test "respects EXDATE exclusions during expansion" do
      adapter_client = %{
        provider_type: :fake,
        provider_module: RecurringWithExdateProvider,
        client: %{calendar_path: "/cal/exdate"}
      }

      start_dt = ~U[2024-01-01 00:00:00Z]
      end_dt = ~U[2024-01-04 00:00:00Z]

      assert {:ok, events, "/cal/exdate"} =
               EventsRead.fetch_events_with_fallback(adapter_client, start_dt, end_dt)

      # COUNT=3 would give Jan 1, 2, 3 but Jan 2 is excluded by EXDATE
      assert length(events) == 2

      start_times =
        events
        |> Enum.map(& &1.start_time)
        |> Enum.sort(DateTime)

      assert start_times == [
               ~U[2024-01-01 09:45:00Z],
               ~U[2024-01-03 09:45:00Z]
             ]
    end

    test "only expands occurrences within the requested range" do
      adapter_client = %{
        provider_type: :fake,
        provider_module: RecurringProvider,
        client: %{calendar_path: "/cal/partial-range"}
      }

      # Range only covers Jan 3-4 (should get 2 of the 5 daily occurrences)
      start_dt = ~U[2024-01-03 00:00:00Z]
      end_dt = ~U[2024-01-05 00:00:00Z]

      assert {:ok, events, "/cal/partial-range"} =
               EventsRead.fetch_events_with_fallback(adapter_client, start_dt, end_dt)

      recurring_events = Enum.filter(events, &(&1.uid == "recurring-daily"))
      assert length(recurring_events) == 2

      start_times =
        recurring_events
        |> Enum.map(& &1.start_time)
        |> Enum.sort(DateTime)

      assert start_times == [
               ~U[2024-01-03 09:45:00Z],
               ~U[2024-01-04 09:45:00Z]
             ]
    end
  end

  defp read_failing(answer) do
    adapter_client = %{
      provider_type: :fake,
      provider_module: FailingProvider,
      client: %{calendar_path: "/cal/failing", answer: answer}
    }

    result =
      EventsRead.fetch_events_with_fallback(
        adapter_client,
        DateTime.add(@base_time, -3600, :second),
        DateTime.add(@base_time, 3600, :second)
      )

    {result, FailingProvider.calls()}
  end
end
