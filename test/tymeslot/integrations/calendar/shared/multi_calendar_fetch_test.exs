defmodule Tymeslot.Integrations.Calendar.Shared.MultiCalendarFetchTest do
  use ExUnit.Case, async: true
  @moduletag :integrations

  alias Tymeslot.Integrations.Calendar.Shared.FetchAggregate.Outcome
  alias Tymeslot.Integrations.Calendar.Shared.MultiCalendarFetch

  # Mock API module for testing
  defmodule MockAPI do
    @spec list_primary_events(any(), any(), any()) :: {:ok, list()}
    def list_primary_events(_integration, _start_time, _end_time) do
      {:ok,
       [
         %{"id" => "primary-1", "summary" => "Primary Event 1"},
         %{"id" => "primary-2", "summary" => "Primary Event 2"}
       ]}
    end

    @spec list_events(any(), any(), any(), any()) :: {:ok, list()}
    def list_events(_integration, calendar_id, _start_time, _end_time) do
      {:ok,
       [
         %{"id" => "#{calendar_id}-1", "summary" => "Event 1 from #{calendar_id}"},
         %{"id" => "#{calendar_id}-2", "summary" => "Event 2 from #{calendar_id}"}
       ]}
    end
  end

  # Holds every read until the test lets it answer.
  defmodule HeldAPI do
    @spec list_events(map(), any(), any(), any()) :: {:ok, list()}
    def list_events(%{test_pid: test_pid}, calendar_id, _start_time, _end_time) do
      send(test_pid, {:reading, self()})

      receive do
        :answer -> {:ok, [%{"id" => "#{calendar_id}-1"}]}
      end
    end
  end

  defmodule FailingAPI do
    @spec list_primary_events(any(), any(), any()) :: {:error, atom()}
    def list_primary_events(_integration, _start_time, _end_time) do
      {:error, :network_error}
    end

    @spec list_events(any(), any(), any(), any()) :: {:error, atom()}
    def list_events(_integration, _calendar_id, _start_time, _end_time) do
      {:error, :timeout}
    end
  end

  describe "get_selected_calendars/1" do
    test "returns calendars with selected=true and valid id" do
      integration = %{
        calendar_list: [
          %{"id" => "cal1", "name" => "Personal", "selected" => true},
          %{"id" => "cal2", "name" => "Work", "selected" => false},
          %{"id" => "cal3", "name" => "Family", "selected" => true}
        ]
      }

      selected = MultiCalendarFetch.get_selected_calendars(integration)

      assert length(selected) == 2
      assert Enum.any?(selected, fn cal -> cal.id == "cal1" end)
      assert Enum.any?(selected, fn cal -> cal.id == "cal3" end)
    end

    test "filters out calendars without id" do
      integration = %{
        calendar_list: [
          %{"name" => "No ID", "selected" => true},
          %{"id" => "cal1", "name" => "Has ID", "selected" => true}
        ]
      }

      selected = MultiCalendarFetch.get_selected_calendars(integration)

      assert length(selected) == 1
      assert List.first(selected).id == "cal1"
    end

    test "filters out calendars with selected=false" do
      integration = %{
        calendar_list: [
          %{"id" => "cal1", "selected" => false},
          %{"id" => "cal2", "selected" => true}
        ]
      }

      selected = MultiCalendarFetch.get_selected_calendars(integration)

      assert length(selected) == 1
      assert List.first(selected).id == "cal2"
    end

    test "returns empty list when no calendars selected" do
      integration = %{
        calendar_list: [
          %{"id" => "cal1", "selected" => false},
          %{"id" => "cal2", "selected" => false}
        ]
      }

      selected = MultiCalendarFetch.get_selected_calendars(integration)

      assert selected == []
    end

    test "returns empty list when calendar_list is empty" do
      integration = %{calendar_list: []}

      selected = MultiCalendarFetch.get_selected_calendars(integration)

      assert selected == []
    end

    test "returns empty list when integration has no calendar_list" do
      integration = %{}

      selected = MultiCalendarFetch.get_selected_calendars(integration)

      assert selected == []
    end

    test "supports atom keys for calendar properties" do
      integration = %{
        calendar_list: [
          %{id: "cal1", name: "Personal", selected: true},
          %{id: "cal2", name: "Work", selected: false}
        ]
      }

      selected = MultiCalendarFetch.get_selected_calendars(integration)

      assert length(selected) == 1
      assert List.first(selected).id == "cal1"
    end

    test "supports mixed atom and string keys" do
      integration = %{
        calendar_list: [
          %{:id => "cal1", "selected" => true},
          %{"id" => "cal2", :selected => true}
        ]
      }

      selected = MultiCalendarFetch.get_selected_calendars(integration)

      assert length(selected) == 2
    end
  end

  describe "list_events_with_selection/4" do
    test "uses primary events when no calendars selected" do
      integration = %{calendar_list: []}

      start_time = DateTime.utc_now()
      end_time = DateTime.add(start_time, 3600, :second)

      assert {:ok, events} =
               MultiCalendarFetch.list_events_with_selection(
                 integration,
                 start_time,
                 end_time,
                 MockAPI
               )

      assert length(events) == 2
      assert Enum.any?(events, fn e -> e["id"] == "primary-1" end)
    end

    test "fetches events from selected calendars in parallel" do
      integration = %{
        calendar_list: [
          %{"id" => "cal1", "selected" => true},
          %{"id" => "cal2", "selected" => true},
          %{"id" => "cal3", "selected" => true}
        ]
      }

      start_time = DateTime.utc_now()
      end_time = DateTime.add(start_time, 3600, :second)

      assert {:ok, events} =
               MultiCalendarFetch.list_events_with_selection(
                 integration,
                 start_time,
                 end_time,
                 MockAPI
               )

      # Should have events from all 3 calendars (2 events per calendar)
      assert length(events) == 6
      assert Enum.any?(events, fn e -> e["id"] == "cal1-1" end)
      assert Enum.any?(events, fn e -> e["id"] == "cal2-1" end)
      assert Enum.any?(events, fn e -> e["id"] == "cal3-1" end)
    end

    test "keeps the busy copy of an event another calendar declined" do
      defmodule DeclinedCopyAPI do
        @spec list_events(any(), any(), any(), any()) :: {:ok, list()}
        def list_events(_integration, "team", _start_time, _end_time),
          do: {:ok, [%{"id" => "shared", "status" => "declined"}]}

        def list_events(_integration, "work", _start_time, _end_time),
          do: {:ok, [%{"id" => "shared", "status" => "confirmed"}]}
      end

      integration = %{
        calendar_list: [
          %{"id" => "team", "selected" => true},
          %{"id" => "work", "selected" => true}
        ]
      }

      start_time = DateTime.utc_now()
      end_time = DateTime.add(start_time, 3600, :second)

      assert {:ok, events} =
               MultiCalendarFetch.list_events_with_selection(
                 integration,
                 start_time,
                 end_time,
                 DeclinedCopyAPI
               )

      assert Enum.map(events, & &1["status"]) == ["declined", "confirmed"]
    end

    test "returns error when all selected calendars fail" do
      integration = %{
        calendar_list: [
          %{"id" => "cal1", "selected" => true},
          %{"id" => "cal2", "selected" => true}
        ]
      }

      start_time = DateTime.utc_now()
      end_time = DateTime.add(start_time, 3600, :second)

      # All calendars failing must surface as an error, not {:ok, []}. An empty list
      # would make every slot appear available and risk double-booking against hidden
      # external events. The error carries the full Outcome (not a flattened atom)
      # so a caller aggregating several integrations can see exactly which
      # calendars failed and why.
      assert {:error, %Outcome{succeeded: 0, failed: failed}} =
               MultiCalendarFetch.list_events_with_selection(
                 integration,
                 start_time,
                 end_time,
                 FailingAPI
               )

      assert length(failed) == 2
      assert Enum.all?(failed, &(&1.reason == :timeout))
    end

    test "fails closed when some calendars error, rather than returning a partial result" do
      # Create a mock that fails for specific calendars
      defmodule PartialFailAPI do
        @spec list_events(any(), binary(), any(), any()) :: {:error, atom()} | {:ok, list()}
        def list_events(_integration, "failing_cal", _start_time, _end_time) do
          {:error, :network_error}
        end

        @spec list_events(any(), any(), any(), any()) :: {:ok, list()}
        def list_events(_integration, calendar_id, _start_time, _end_time) do
          {:ok, [%{"id" => "#{calendar_id}-1", "summary" => "Event"}]}
        end
      end

      integration = %{
        calendar_list: [
          %{"id" => "cal1", "selected" => true},
          %{"id" => "failing_cal", "selected" => true},
          %{"id" => "cal2", "selected" => true}
        ]
      }

      start_time = DateTime.utc_now()
      end_time = DateTime.add(start_time, 3600, :second)

      # `failing_cal` errors with a transient network failure, so its busy time
      # is unknown — not known-empty. Returning the two calendars that did
      # respond would be indistinguishable from a complete fetch and would
      # offer slots over whatever sits in the calendar that didn't answer.
      # The failing calendar's own id/reason survive in the returned Outcome.
      assert {:error, %Outcome{succeeded: 2, failed: [%{source: "failing_cal", reason: reason}]}} =
               MultiCalendarFetch.list_events_with_selection(
                 integration,
                 start_time,
                 end_time,
                 PartialFailAPI
               )

      assert reason == :network_error
    end

    test "tolerates a deleted calendar (404) on a plain-map integration without crashing" do
      defmodule NotFoundAPI do
        @spec list_events(any(), binary(), any(), any()) ::
                {:error, atom(), binary()} | {:ok, list()}
        def list_events(_integration, "deleted_cal", _start_time, _end_time) do
          {:error, :not_found, "Calendar not found"}
        end

        def list_events(_integration, calendar_id, _start_time, _end_time) do
          {:ok, [%{"id" => "#{calendar_id}-1", "summary" => "Event"}]}
        end
      end

      integration = %{
        calendar_list: [
          %{"id" => "cal1", "selected" => true},
          %{"id" => "deleted_cal", "selected" => true}
        ]
      }

      start_time = DateTime.utc_now()
      end_time = DateTime.add(start_time, 3600, :second)

      assert {:ok, events} =
               MultiCalendarFetch.list_events_with_selection(
                 integration,
                 start_time,
                 end_time,
                 NotFoundAPI
               )

      assert Enum.map(events, & &1["id"]) == ["cal1-1"]
    end

    test "classifies a 3-tuple provider error on one calendar as a hard failure instead of crashing" do
      defmodule UnauthorizedOnOneAPI do
        @spec list_events(any(), binary(), any(), any()) ::
                {:error, atom(), binary()} | {:ok, list()}
        def list_events(_integration, "unauthorized_cal", _start_time, _end_time) do
          {:error, :unauthorized, "Token expired or invalid"}
        end

        def list_events(_integration, calendar_id, _start_time, _end_time) do
          {:ok, [%{"id" => "#{calendar_id}-1", "summary" => "Event"}]}
        end
      end

      integration = %{
        calendar_list: [
          %{"id" => "cal1", "selected" => true},
          %{"id" => "unauthorized_cal", "selected" => true}
        ]
      }

      start_time = DateTime.utc_now()
      end_time = DateTime.add(start_time, 3600, :second)

      assert {:error,
              %Outcome{succeeded: 1, failed: [%{source: "unauthorized_cal", reason: reason}]}} =
               MultiCalendarFetch.list_events_with_selection(
                 integration,
                 start_time,
                 end_time,
                 UnauthorizedOnOneAPI
               )

      assert reason == :unauthorized
    end

    test "classifies a 3-tuple provider error on every calendar as a hard failure instead of crashing" do
      defmodule UnauthorizedOnAllAPI do
        @spec list_events(any(), any(), any(), any()) :: {:error, atom(), binary()}
        def list_events(_integration, _calendar_id, _start_time, _end_time) do
          {:error, :unauthorized, "Token expired or invalid"}
        end
      end

      integration = %{
        calendar_list: [
          %{"id" => "cal1", "selected" => true},
          %{"id" => "cal2", "selected" => true}
        ]
      }

      start_time = DateTime.utc_now()
      end_time = DateTime.add(start_time, 3600, :second)

      assert {:error, %Outcome{succeeded: 0, failed: failed}} =
               MultiCalendarFetch.list_events_with_selection(
                 integration,
                 start_time,
                 end_time,
                 UnauthorizedOnAllAPI
               )

      assert length(failed) == 2
      assert Enum.all?(failed, &(&1.reason == :unauthorized))
    end

    test "returns an empty result when every selected calendar is confirmed absent" do
      defmodule AllDeletedAPI do
        @spec list_events(any(), any(), any(), any()) :: {:error, atom(), binary()}
        def list_events(_integration, _calendar_id, _start_time, _end_time) do
          {:error, :not_found, "Calendar not found"}
        end
      end

      integration = %{
        calendar_list: [
          %{"id" => "cal1", "selected" => true},
          %{"id" => "cal2", "selected" => true}
        ]
      }

      start_time = DateTime.utc_now()
      end_time = DateTime.add(start_time, 3600, :second)

      # Every selected calendar was deleted on the provider side. There is no
      # hard failure here (each 404 is a confirmed-absent source, already
      # de-selected as a side effect), so this is a known-empty busy set, not
      # a fetch failure.
      assert {:ok, []} =
               MultiCalendarFetch.list_events_with_selection(
                 integration,
                 start_time,
                 end_time,
                 AllDeletedAPI
               )
    end

    # Google refuses an account's reads past its concurrent limit.
    test "reads no more than 20 calendars at once" do
      test_pid = self()
      calendar_list = for i <- 1..25, do: %{"id" => "cal#{i}", "selected" => true}
      start_time = DateTime.utc_now()

      fetch =
        Task.async(fn ->
          MultiCalendarFetch.list_events_with_selection(
            %{calendar_list: calendar_list, test_pid: test_pid},
            start_time,
            DateTime.add(start_time, 3600, :second),
            HeldAPI
          )
        end)

      in_flight = for _read <- 1..20, do: assert_reading()
      refute_receive {:reading, _pid}, 50

      Enum.each(in_flight, &send(&1, :answer))
      for _read <- 1..5, do: send(assert_reading(), :answer)

      assert {:ok, events} = Task.await(fetch)
      assert length(events) == 25
    end

    defp assert_reading do
      assert_receive {:reading, pid}
      pid
    end

    test "uses atom keys for calendar id access" do
      integration = %{
        calendar_list: [
          %{id: "cal1", selected: true}
        ]
      }

      start_time = DateTime.utc_now()
      end_time = DateTime.add(start_time, 3600, :second)

      assert {:ok, events} =
               MultiCalendarFetch.list_events_with_selection(
                 integration,
                 start_time,
                 end_time,
                 MockAPI
               )

      assert length(events) == 2
    end
  end
end
