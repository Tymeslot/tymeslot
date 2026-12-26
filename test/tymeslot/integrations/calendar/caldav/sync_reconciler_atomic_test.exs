defmodule Tymeslot.Integrations.Calendar.CalDAV.SyncReconcilerAtomicTest do
  @moduledoc """
  Atomicity tests for `SyncReconciler.process_full_fetch/7` and
  `process_tier1/3`.

  Proves that cache upserts and deletions commit together, and that a
  failure during the delete step rolls the whole batch back so the cache
  never observes a partial sync.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :integrations
  @moduletag :unit

  import Tymeslot.Test.ClockHelpers

  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.CalDAV.SyncReconciler
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Repo

  setup do
    integration =
      insert(:calendar_integration,
        provider: "caldav",
        calendar_paths: ["/cal/"]
      )

    {:ok, integration: integration}
  end

  describe "process_full_fetch/7" do
    test "commits upserts and deletions together", %{integration: integration} do
      # Seed a stale event that should be deleted by the sync
      stale =
        insert(:provider_calendar_event,
          calendar_integration: integration,
          uid: "stale-uid",
          provider: "caldav",
          provider_calendar_id: "/cal/",
          provider_event_id: "/cal/stale-uid.ics",
          start_at: ~U[2026-04-15 10:00:00.000000Z],
          end_at: ~U[2026-04-15 11:00:00.000000Z],
          synced_at: ~U[2026-04-15 00:00:00.000000Z]
        )

      raw_ical_body = """
      BEGIN:VCALENDAR
      VERSION:2.0
      BEGIN:VEVENT
      UID:fresh-uid
      SUMMARY:Fresh event
      END:VEVENT
      END:VCALENDAR
      """

      # Server response contains one new event; "stale-uid" is absent and
      # should be deleted.
      raw_events = [
        %{
          uid: "fresh-uid",
          summary: "Fresh event",
          provider_event_id: "/cal/fresh-uid.ics",
          start_time: ~U[2026-04-15 14:00:00Z],
          end_time: ~U[2026-04-15 15:00:00Z],
          description: nil,
          location: nil,
          all_day: false,
          timezone: "UTC",
          status: "confirmed",
          transparency: "opaque",
          attendees: [],
          organiser: nil,
          recurrence_rule: nil,
          recurrence_exceptions: [],
          etag: "\"fresh-etag\"",
          raw_ical: raw_ical_body
        }
      ]

      start_time = ~U[2026-04-01 00:00:00Z]
      end_time = ~U[2026-04-30 00:00:00Z]
      sync_started_at = ~U[2026-04-15 12:00:00.000000Z]

      assert :ok =
               SyncReconciler.process_full_fetch(
                 integration,
                 raw_events,
                 start_time,
                 end_time,
                 sync_started_at,
                 "/cal/"
               )

      # The stale event is gone and the fresh one is present.
      assert {:error, :not_found} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "stale-uid")

      assert {:ok, %ProviderCalendarEventSchema{summary: "Fresh event", raw_ical: persisted}} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "fresh-uid")

      assert persisted == raw_ical_body

      # The original row has really been deleted, not just shadowed.
      refute Repo.reload(stale)
    end

    # Deliberately no rollback-path test at this boundary. The original test
    # asserted that duplicate uids in one batch triggered Postgres's
    # "ON CONFLICT DO UPDATE cannot affect row a second time" error, which
    # `upsert_cache` would rescue into `{:error, _}` and `Repo.rollback`
    # would observe. That trigger became obsolete once `upsert_batch`
    # started deduping by `{calendar_integration_id, uid}` to cope with
    # Google's duplicate-recurring-instance responses — the insert now
    # silently collapses to a single row and succeeds, so there is no
    # error for the transaction to roll back.
    #
    # The dedup behaviour that invalidated this trigger is pinned by
    # `provider_calendar_event_queries_test.exs` ("deduplicates entries
    # with the same uid within a single batch"). The rollback wrapping
    # itself is a straight `Repo.transaction(fn -> … Repo.rollback(_) end)`
    # in `SyncReconciler.apply_read/4` — changing it would
    # require a new error trigger, at which point this suite is the right
    # place to regain rollback coverage.
  end

  describe "ownership flagging on the atomic paths" do
    # Both atomic paths call `Sync.upsert_cache/2` directly rather than
    # `persist_normalised_events/2`, and they are every tier CalDAV runs in
    # production. While the flagging sat in `persist_normalised_events/2`,
    # that meant no CalDAV row was ever marked as Tymeslot's own, and the
    # `:keep_local` recovery `CalDAV.OfflineQueue` grants on the strength of
    # the flag applied to nothing.
    test "process_full_fetch/7 marks a row mirroring one of our meetings", %{
      integration: integration
    } do
      insert(:meeting, calendar_integration_id: integration.id, calendar_uid: "ours-uid")

      assert :ok =
               SyncReconciler.process_full_fetch(
                 integration,
                 [raw_event("ours-uid"), raw_event("theirs-uid")],
                 ~U[2026-04-01 00:00:00Z],
                 ~U[2026-04-30 00:00:00Z],
                 ~U[2026-04-15 12:00:00.000000Z],
                 "/cal/"
               )

      assert {:ok, %ProviderCalendarEventSchema{created_by_tymeslot: true}} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "ours-uid")

      assert {:ok, %ProviderCalendarEventSchema{created_by_tymeslot: false}} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "theirs-uid")
    end

    test "process_tier1/3 marks a row mirroring one of our meetings", %{
      integration: integration
    } do
      insert(:meeting, calendar_integration_id: integration.id, calendar_uid: "ours-uid")

      assert :ok = SyncReconciler.process_tier1(integration, [raw_event("ours-uid")], [])

      assert {:ok, %ProviderCalendarEventSchema{created_by_tymeslot: true}} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "ours-uid")
    end

    test "flags a row that was already cached from an earlier sync", %{
      integration: integration
    } do
      # The realistic shape: the booking is written to the calendar, comes back
      # through a sync before anything links it, and only then does the meeting
      # become matchable. The row is a conflict by that point, so this is the
      # case the ON CONFLICT clause alone cannot reach.
      assert :ok = SyncReconciler.process_tier1(integration, [raw_event("ours-uid")], [])

      assert {:ok, %ProviderCalendarEventSchema{created_by_tymeslot: false}} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "ours-uid")

      insert(:meeting, calendar_integration_id: integration.id, calendar_uid: "ours-uid")

      assert :ok = SyncReconciler.process_tier1(integration, [raw_event("ours-uid")], [])

      assert {:ok, %ProviderCalendarEventSchema{created_by_tymeslot: true}} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "ours-uid")
    end
  end

  describe "process_full_fetch/7 deletion circuit breaker" do
    @start_time ~U[2026-04-01 00:00:00Z]
    @end_time ~U[2026-04-30 00:00:00Z]
    @sync_started_at ~U[2026-04-15 12:00:00.000000Z]

    @day 24 * 60 * 60

    # Long before @sync_started_at, as an unchanged event is on a server that
    # returns only what changed: how long the breaker waits has nothing to do
    # with it.
    @confirmed_at ~U[2026-04-12 00:00:00.000000Z]

    setup do
      freeze_clock(@sync_started_at)
    end

    defp seed_cached_event(integration, uid, attrs \\ []) do
      insert(
        :provider_calendar_event,
        Keyword.merge(
          [
            calendar_integration: integration,
            uid: uid,
            provider: "caldav",
            provider_calendar_id: "/cal/",
            provider_event_id: "/cal/#{uid}.ics",
            start_at: ~U[2026-04-15 10:00:00.000000Z],
            end_at: ~U[2026-04-15 11:00:00.000000Z],
            synced_at: @confirmed_at
          ],
          attrs
        )
      )
    end

    # Reads the calendar at `path` as one that lists `uids`.
    defp read(integration, uids, path \\ "/cal/") do
      SyncReconciler.process_full_fetch(
        integration,
        Enum.map(uids, &raw_event/1),
        @start_time,
        @end_time,
        Clock.utc_now(),
        path
      )
    end

    defp cached_uids(integration),
      do: integration.id |> ProviderCalendarEventQueries.list_refs() |> Enum.map(&elem(&1, 0))

    defp raw_event(uid) do
      %{
        uid: uid,
        summary: "Event #{uid}",
        href: "/cal/#{uid}.ics",
        start_time: ~U[2026-04-15 14:00:00Z],
        end_time: ~U[2026-04-15 15:00:00Z],
        description: nil,
        location: nil,
        all_day: false,
        timezone: "UTC",
        status: "confirmed",
        transparency: "opaque",
        attendees: [],
        organiser: nil,
        recurrence_rule: nil,
        recurrence_exceptions: [],
        etag: "\"e-#{uid}\"",
        raw_ical:
          "BEGIN:VCALENDAR\nVERSION:2.0\nBEGIN:VEVENT\nUID:#{uid}\nEND:VEVENT\nEND:VCALENDAR\n"
      }
    end

    test "refuses deletions and rolls back on an empty listing over a populated cache",
         %{integration: integration} do
      for i <- 1..3, do: seed_cached_event(integration, "cached-#{i}")

      # A syntactically valid but empty response must never be read as "every
      # event was deleted" — that would auto-cancel every linked meeting.
      assert {:error, :suspicious_bulk_deletion} =
               SyncReconciler.process_full_fetch(
                 integration,
                 [],
                 @start_time,
                 @end_time,
                 @sync_started_at,
                 "/cal/"
               )

      for i <- 1..3 do
        assert {:ok, _event} =
                 ProviderCalendarEventQueries.get_by_uid(integration.id, "cached-#{i}")
      end
    end

    test "refuses deletions when most of a non-trivial cache would be removed",
         %{integration: integration} do
      for i <- 1..6, do: seed_cached_event(integration, "cached-#{i}")

      # Server returns only 1 of the 6 cached events → 5/6 (83%) would vanish.
      assert {:error, :suspicious_bulk_deletion} =
               SyncReconciler.process_full_fetch(
                 integration,
                 [raw_event("cached-1")],
                 @start_time,
                 @end_time,
                 @sync_started_at,
                 "/cal/"
               )

      for i <- 1..6 do
        assert {:ok, _event} =
                 ProviderCalendarEventQueries.get_by_uid(integration.id, "cached-#{i}")
      end
    end

    test "still reconciles an ordinary minority of missing events",
         %{integration: integration} do
      for i <- 1..6, do: seed_cached_event(integration, "cached-#{i}")

      # Server returns 4 of 6 cached → 2/6 (33%) missing, below the threshold.
      fetched = Enum.map(1..4, &raw_event("cached-#{&1}"))

      assert :ok =
               SyncReconciler.process_full_fetch(
                 integration,
                 fetched,
                 @start_time,
                 @end_time,
                 @sync_started_at,
                 "/cal/"
               )

      assert {:error, :not_found} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "cached-5")

      assert {:error, :not_found} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "cached-6")

      assert {:ok, _event} = ProviderCalendarEventQueries.get_by_uid(integration.id, "cached-1")
    end

    # Five missing rows clear the minimum cache size on their own, so this is
    # the case that tells a share of the whole window apart from a share of
    # only the rows the server left out (which is always all of them).
    test "measures the share against every cached row, including those the fetch returns",
         %{integration: integration} do
      for i <- 1..10, do: seed_cached_event(integration, "cached-#{i}")

      # Server returns 5 of 10 cached → 5/10 (50%) missing, below the threshold.
      fetched = Enum.map(1..5, &raw_event("cached-#{&1}"))

      assert :ok =
               SyncReconciler.process_full_fetch(
                 integration,
                 fetched,
                 @start_time,
                 @end_time,
                 @sync_started_at,
                 "/cal/"
               )

      for i <- 1..5 do
        assert {:ok, _event} =
                 ProviderCalendarEventQueries.get_by_uid(integration.id, "cached-#{i}")
      end

      for i <- 6..10 do
        assert {:error, :not_found} =
                 ProviderCalendarEventQueries.get_by_uid(integration.id, "cached-#{i}")
      end
    end

    test "reconciles an empty listing once it has been refused for a day", %{
      integration: integration
    } do
      # A calendar the user genuinely emptied produces the same listing as a
      # failed read. Without a release the refusal blocks the sync token and the
      # integration deadlocks: every later cycle re-fetches the same empty
      # listing and refuses again, forever.
      seed_cached_event(integration, "cached-1")

      assert {:error, :suspicious_bulk_deletion} = read(integration, [])
      advance_clock(@day - 1)
      assert {:error, :suspicious_bulk_deletion} = read(integration, [])
      assert cached_uids(integration) == ["cached-1"]

      advance_clock(1)
      assert :ok = read(integration, [])
      assert cached_uids(integration) == []
    end

    test "releases the ratio-based refusal after a day too", %{integration: integration} do
      for i <- 1..6, do: seed_cached_event(integration, "cached-#{i}")

      assert {:error, :suspicious_bulk_deletion} = read(integration, ["cached-1"])
      advance_clock(@day)
      assert :ok = read(integration, ["cached-1"])
      assert cached_uids(integration) == ["cached-1"]
    end

    for {name, listed} <- [{"in full", 1..6}, {"in part", 1..4}] do
      test "starts the day afresh once a listing has come back #{name}", %{
        integration: integration
      } do
        for i <- 1..6, do: seed_cached_event(integration, "cached-#{i}")
        listed = Enum.map(unquote(Macro.escape(listed)), &"cached-#{&1}")

        assert {:error, :suspicious_bulk_deletion} = read(integration, [])
        advance_clock(@day - 60)
        assert :ok = read(integration, listed)
        advance_clock(120)
        assert {:error, :suspicious_bulk_deletion} = read(integration, [])
        assert Enum.sort(cached_uids(integration)) == listed

        advance_clock(@day)
        assert :ok = read(integration, [])
        assert cached_uids(integration) == []
      end
    end

    test "is not hastened by an event recorded missing long before", %{integration: integration} do
      seed_cached_event(integration, "cached-1", missing_since: @confirmed_at)

      assert {:error, :suspicious_bulk_deletion} = read(integration, [])
      assert cached_uids(integration) == ["cached-1"]
    end

    test "waits a day for each calendar, whatever another one lists", %{integration: integration} do
      seed_cached_event(integration, "cached-1")

      seed_cached_event(integration, "other-1",
        provider_calendar_id: "/other/",
        provider_event_id: "/other/other-1.ics"
      )

      assert {:error, :suspicious_bulk_deletion} = read(integration, [])
      advance_clock(@day)
      assert {:error, :suspicious_bulk_deletion} = read(integration, [], "/other/")
      assert :ok = read(integration, [])
      assert cached_uids(integration) == ["other-1"]
    end
  end

  describe "process_tier1/3" do
    test "commits upserts and href-based deletions together",
         %{integration: integration} do
      _stale =
        insert(:provider_calendar_event,
          calendar_integration: integration,
          uid: "deleted-uid",
          provider: "caldav",
          provider_calendar_id: "/cal/",
          provider_event_id: "/cal/deleted.ics",
          start_at: ~U[2026-04-15 10:00:00.000000Z],
          end_at: ~U[2026-04-15 11:00:00.000000Z],
          synced_at: ~U[2026-04-15 00:00:00.000000Z]
        )

      raw_events = [
        %{
          uid: "fresh-uid",
          summary: "Fresh event",
          provider_event_id: "/cal/fresh-uid.ics",
          start_time: ~U[2026-04-15 14:00:00Z],
          end_time: ~U[2026-04-15 15:00:00Z],
          description: nil,
          location: nil,
          all_day: false,
          timezone: "UTC",
          status: "confirmed",
          transparency: "opaque",
          attendees: [],
          organiser: nil,
          recurrence_rule: nil,
          recurrence_exceptions: [],
          etag: "\"fresh-etag\""
        }
      ]

      deleted_hrefs = ["/cal/deleted.ics"]

      assert :ok = SyncReconciler.process_tier1(integration, raw_events, deleted_hrefs)

      assert {:error, :not_found} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "deleted-uid")

      assert {:ok, %ProviderCalendarEventSchema{summary: "Fresh event"}} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "fresh-uid")
    end
  end
end
