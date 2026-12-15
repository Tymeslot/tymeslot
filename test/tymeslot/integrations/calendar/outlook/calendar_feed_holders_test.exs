defmodule Tymeslot.Integrations.Calendar.Outlook.CalendarFeedHoldersTest do
  @moduledoc """
  Which calendar's copy a meeting's cached row stands for when several
  selected Outlook calendars hold one, and what becomes of the row when
  they change: a calendar that blocks availability outranks one that does
  not, so the meeting's busy time is published, and a calendar dropped
  while its rows cannot be handed over keeps them for the next sync.

  Only the HTTP client is stubbed, with Graph as this account sees it
  (`Tymeslot.Test.OutlookCalendarFeeds`). The hand-over failure is made by
  a trigger, so the module runs alone.
  """

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integration
  @moduletag sync: [:mox_global, :migrations]

  import Mox
  import Tymeslot.Test.OutlookCalendarFeeds

  alias Tymeslot.FreeBusy
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPI, as: OutlookCalendarAPI
  alias Tymeslot.Integrations.Calendar.Outlook.SyncCycle
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries

  # The circuit breaker runs the reads in its own process.
  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub_with(OutlookCalendarAPIMock, OutlookCalendarAPI)
    :ok
  end

  describe "a meeting held by a calendar that does not block and one that does" do
    setup do
      # The meeting's two copies: the account's own, in its default calendar,
      # and the one in Pat's calendar.
      own_copy =
        event("own-copy", "Standup", "2030-06-05T09:00:00", "2030-06-05T10:00:00", %{
          "iCalUId" => "ical-standup"
        })

      pat_copy = %{own_copy | "id" => "pat-copy"}
      profile = insert(:profile)

      %{profile: profile, own_copy: own_copy, pat_copy: pat_copy}
    end

    test "is published busy from the blocking one", %{
      profile: profile,
      own_copy: own_copy,
      pat_copy: pat_copy
    } do
      graph(%{
        {:link, "default"} => page([own_copy], "default"),
        {:start, "pat-cal"} => page([pat_copy], "pat-1")
      })

      integration = outlook(user: profile.user, calendar_list: blocking_list(false))

      assert :ok = SyncCycle.run(integration)

      assert grid(integration) == %{"Standup" => "pat-cal"}
      assert busy_starts(profile) == [~U[2030-06-05 09:00:00Z]]

      # The default feed's yielded copy is kept for a hand-over, and the
      # next sync leaves the row where it is.
      assert feed(integration, "own-default")["yielded"] == %{"ical-standup" => "own-copy"}
      graph(%{{:link, "pat-1"} => page([], "pat-1")})

      assert :ok = SyncCycle.run(reload(integration))

      assert grid(integration) == %{"Standup" => "pat-cal"}
      assert busy_starts(profile) == [~U[2030-06-05 09:00:00Z]]
    end

    test "is handed to the default copy when the blocking calendar's copy is removed", %{
      profile: profile,
      own_copy: own_copy,
      pat_copy: pat_copy
    } do
      graph(%{
        {:link, "default"} => page([own_copy], "default"),
        {:start, "pat-cal"} => page([pat_copy], "pat-1")
      })

      integration = outlook(user: profile.user, calendar_list: blocking_list(false))
      assert :ok = SyncCycle.run(integration)

      graph(
        %{{:link, "pat-1"} => page([%{"id" => "pat-copy", "@removed" => %{}}], "pat-2")},
        %{
          "/me/events/own-copy" =>
            {:ok, %Req.Response{status: 200, body: Jason.encode!(own_copy)}}
        }
      )

      assert :ok = SyncCycle.run(reload(integration))

      assert grid(integration) == %{"Standup" => "own-default"}
    end

    test "moves to the blocking one at the next sync after the default stops blocking", %{
      profile: profile,
      pat_copy: pat_copy
    } do
      integration =
        outlook(
          user: profile.user,
          calendar_list: blocking_list(false),
          graph_calendar_feeds: %{
            "pat-cal" => %{
              "delta_link" => delta_link("pat-1"),
              "bootstrapped_at" => DateTime.to_iso8601(DateTime.utc_now(:second)),
              # Decided while the default calendar blocked.
              "precedence" => %{"own-default" => 0, "pat-cal" => 2},
              "yielded" => %{"ical-standup" => "pat-copy"}
            }
          }
        )

      insert(:provider_calendar_event,
        calendar_integration: integration,
        provider: "outlook",
        provider_calendar_id: "own-default",
        provider_event_id: "own-copy",
        uid: "ical-standup",
        summary: "Standup",
        start_at: ~U[2030-06-05 09:00:00Z],
        end_at: ~U[2030-06-05 10:00:00Z]
      )

      assert busy_starts(profile) == []

      graph(%{
        {:link, "pat-1"} => page([], "pat-1"),
        {:start, "pat-cal"} => page([pat_copy], "pat-2")
      })

      assert :ok = SyncCycle.run(integration)

      assert grid(integration) == %{"Standup" => "pat-cal"}
      assert busy_starts(profile) == [~U[2030-06-05 09:00:00Z]]
    end

    defp blocking_list(default_blocks?) do
      calendar_list()
      |> List.delete_at(1)
      |> List.update_at(0, &Map.put(&1, "blocks_availability", default_blocks?))
    end

    defp busy_starts(profile) do
      profile
      |> FreeBusy.busy_intervals(~U[2030-06-01 00:00:00Z], ~U[2030-06-30 00:00:00Z])
      |> Enum.map(fn {from, _to} -> DateTime.truncate(from, :second) end)
    end
  end

  describe "a calendar deselected while its rows cannot be handed over" do
    setup do
      # Pat's calendar yielded its copy of a meeting whose row the deselected
      # Projects calendar holds.
      calendar_list = List.update_at(calendar_list(), 1, &Map.put(&1, "selected", false))

      integration =
        outlook(
          calendar_list: calendar_list,
          graph_calendar_feeds: %{
            "own-projects" => %{
              "delta_link" => delta_link("proj-1"),
              "bootstrapped_at" => DateTime.to_iso8601(DateTime.utc_now(:second))
            },
            "pat-cal" => %{
              "delta_link" => delta_link("pat-1"),
              "bootstrapped_at" => DateTime.to_iso8601(DateTime.utc_now(:second)),
              "yielded" => %{"ical-standup" => "pat-copy"}
            }
          }
        )

      insert(:provider_calendar_event,
        calendar_integration: integration,
        provider: "outlook",
        provider_calendar_id: "own-projects",
        provider_event_id: "proj-copy",
        uid: "ical-standup",
        summary: "Standup",
        start_at: ~U[2030-06-05 09:00:00Z],
        end_at: ~U[2030-06-05 10:00:00Z]
      )

      pat_copy =
        event("pat-copy", "Standup", "2030-06-05T09:00:00", "2030-06-05T10:00:00", %{
          "iCalUId" => "ical-standup"
        })

      graph(
        %{{:link, "pat-1"} => page([], "pat-1")},
        %{
          "/me/calendars/pat-cal/events/pat-copy" =>
            {:ok, %Req.Response{status: 200, body: Jason.encode!(pat_copy)}}
        }
      )

      %{integration: integration}
    end

    test "keeps the row and its feed, and hands them over at the next sync", %{
      integration: integration
    } do
      refuse_cache_writes("ical-standup")

      assert :ok = SyncCycle.run(integration)

      assert {:ok, %{provider_calendar_id: "own-projects"}} = standup(integration)
      assert Map.has_key?(reload(integration).graph_calendar_feeds, "own-projects")

      Repo.query!("DROP TRIGGER refuse_test_cache_writes ON provider_calendar_events")

      assert :ok = SyncCycle.run(reload(integration))

      assert {:ok, %{provider_calendar_id: "pat-cal", provider_event_id: "pat-copy"}} =
               standup(integration)

      refute Map.has_key?(reload(integration).graph_calendar_feeds, "own-projects")
    end

    defp standup(integration),
      do: ProviderCalendarEventQueries.get_by_uid(integration.id, "ical-standup")

    # The database refuses any write of the row, so the hand-over's
    # transaction fails. Rolled back with the test's own transaction.
    defp refuse_cache_writes(uid) do
      Repo.query!("""
      CREATE FUNCTION refuse_test_cache_writes() RETURNS trigger AS $$
      BEGIN
        IF NEW.uid = '#{uid}' THEN
          RAISE EXCEPTION 'cache writes for #{uid} refused by the test';
        END IF;
        RETURN NEW;
      END
      $$ LANGUAGE plpgsql
      """)

      Repo.query!("""
      CREATE TRIGGER refuse_test_cache_writes BEFORE INSERT OR UPDATE ON provider_calendar_events
      FOR EACH ROW EXECUTE FUNCTION refuse_test_cache_writes()
      """)
    end
  end
end
