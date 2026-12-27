defmodule Tymeslot.Integrations.Calendar.ProviderCalendarEventQueriesMutationTest do
  use Tymeslot.DataCase, async: true

  @moduletag :database
  @moduletag :queries

  alias Tymeslot.Integrations.Calendar.IntegrationCacheQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema

  defp build_event_attrs(integration, overrides) do
    now = DateTime.utc_now(:microsecond)

    Map.merge(
      %{
        uid: "event-#{System.unique_integer([:positive])}",
        calendar_integration_id: integration.id,
        provider: "google",
        provider_calendar_id: "primary",
        start_at: now,
        end_at: DateTime.add(now, 3600, :second),
        all_day: false,
        transparency: "opaque",
        status: "confirmed",
        summary: "Test Event",
        synced_at: now,
        provider_metadata: %{}
      },
      overrides
    )
  end

  # One `insert_all` for `count` rows, so a test about chunking does not pay for
  # a factory insert per row. A row carries 15 columns, so the sizes these tests
  # use stay well below PostgreSQL's 65,535 bind-parameter limit.
  defp insert_bulk_events(integration, count, overrides_fun) do
    now = DateTime.utc_now(:microsecond)

    rows =
      Enum.map(1..count, fn n ->
        integration
        |> build_event_attrs(overrides_fun.(n))
        |> Map.merge(%{inserted_at: now, updated_at: now})
      end)

    {^count, nil} = Repo.insert_all(ProviderCalendarEventSchema, rows)
    rows
  end

  describe "upsert_batch/1" do
    test "returns {:ok, 0} for empty list" do
      assert {:ok, 0} = ProviderCalendarEventQueries.upsert_batch([])
    end

    test "inserts new events" do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user)

      attrs1 = build_event_attrs(integration, %{uid: "batch-1", summary: "Event 1"})
      attrs2 = build_event_attrs(integration, %{uid: "batch-2", summary: "Event 2"})

      assert {:ok, 2} = ProviderCalendarEventQueries.upsert_batch([attrs1, attrs2])

      events =
        Repo.all(
          from(e in ProviderCalendarEventSchema,
            where: e.calendar_integration_id == ^integration.id,
            order_by: e.uid
          )
        )

      assert [%{uid: "batch-1", summary: "Event 1"}, %{uid: "batch-2", summary: "Event 2"}] =
               events
    end

    test "updates existing events on uid conflict" do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user)

      attrs = build_event_attrs(integration, %{uid: "update-me", summary: "Original"})
      {:ok, 1} = ProviderCalendarEventQueries.upsert_batch([attrs])

      updated_attrs = %{attrs | summary: "Updated"}
      {:ok, 1} = ProviderCalendarEventQueries.upsert_batch([updated_attrs])

      [event] =
        Repo.all(
          from(e in ProviderCalendarEventSchema,
            where:
              e.calendar_integration_id == ^integration.id and
                e.uid == "update-me"
          )
        )

      assert event.summary == "Updated"
    end

    test "persists recurring events with recurrence_exceptions" do
      # Regression: recurrence_exceptions is typed {:array, :date}, so events
      # produced by the CalDAV event processor (which sources EXDATE from the
      # iCal parser) must round-trip through insert_all without a type clash.
      user = insert(:user)
      integration = insert(:calendar_integration, user: user)

      attrs =
        build_event_attrs(integration, %{
          uid: "recurring-with-exdate",
          recurrence_rule: "FREQ=WEEKLY;COUNT=3",
          recurrence_exceptions: [~D[2026-04-15], ~D[2026-04-22]]
        })

      assert {:ok, 1} = ProviderCalendarEventQueries.upsert_batch([attrs])

      [event] =
        Repo.all(
          from(e in ProviderCalendarEventSchema,
            where:
              e.calendar_integration_id == ^integration.id and
                e.uid == "recurring-with-exdate"
          )
        )

      assert event.recurrence_exceptions == [~D[2026-04-15], ~D[2026-04-22]]
    end

    test "raises created_by_tymeslot on a row that already exists" do
      # `replace_fields/0` omits the column, so the ON CONFLICT clause cannot
      # set it. Every row past a calendar's first sync is a conflict, so
      # without a separate raise the flag could only ever land on a brand-new
      # row — which is why no CalDAV cache row carried it.
      user = insert(:user)
      integration = insert(:calendar_integration, user: user)

      attrs = build_event_attrs(integration, %{uid: "claim-me"})
      {:ok, 1} = ProviderCalendarEventQueries.upsert_batch([attrs])

      {:ok, 1} =
        ProviderCalendarEventQueries.upsert_batch([
          Map.put(attrs, :created_by_tymeslot, true)
        ])

      assert %{created_by_tymeslot: true} =
               Repo.one!(
                 from(e in ProviderCalendarEventSchema,
                   where: e.calendar_integration_id == ^integration.id and e.uid == "claim-me"
                 )
               )
    end

    test "never clears created_by_tymeslot on a row that already carries it" do
      # The ownership lookup can legitimately miss — a meeting outside the
      # queried window, say — and a false must not retract the flag
      # `CalDAV.QueueWiring` raised when Tymeslot itself wrote the event.
      # Clearing it would revoke OfflineQueue's `:keep_local` recovery.
      user = insert(:user)
      integration = insert(:calendar_integration, user: user)

      attrs = build_event_attrs(integration, %{uid: "ours", created_by_tymeslot: true})
      {:ok, 1} = ProviderCalendarEventQueries.upsert_batch([attrs])

      {:ok, 1} =
        ProviderCalendarEventQueries.upsert_batch([
          Map.put(attrs, :created_by_tymeslot, false)
        ])

      assert %{created_by_tymeslot: true} =
               Repo.one!(
                 from(e in ProviderCalendarEventSchema,
                   where: e.calendar_integration_id == ^integration.id and e.uid == "ours"
                 )
               )
    end

    test "raises the flag only on the rows the batch claims" do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user)

      ours = build_event_attrs(integration, %{uid: "ours", created_by_tymeslot: true})
      theirs = build_event_attrs(integration, %{uid: "theirs"})

      {:ok, 2} = ProviderCalendarEventQueries.upsert_batch([ours, theirs])

      flags =
        Repo.all(
          from(e in ProviderCalendarEventSchema,
            where: e.calendar_integration_id == ^integration.id,
            order_by: e.uid,
            select: {e.uid, e.created_by_tymeslot}
          )
        )

      assert flags == [{"ours", true}, {"theirs", false}]
    end

    test "deduplicates entries with the same uid within a single batch" do
      # Regression: Google can return multiple instances of a recurring event
      # series (all sharing the same iCalUID) in one incremental sync response.
      # PostgreSQL rejects ON CONFLICT DO UPDATE when two rows in the same
      # command target the same constrained key; we must deduplicate first.
      user = insert(:user)
      integration = insert(:calendar_integration, user: user)

      attrs_first = build_event_attrs(integration, %{uid: "dup-uid", summary: "First"})
      attrs_last = build_event_attrs(integration, %{uid: "dup-uid", summary: "Last"})

      assert {:ok, _result} =
               ProviderCalendarEventQueries.upsert_batch([attrs_first, attrs_last])

      [event] =
        Repo.all(
          from(e in ProviderCalendarEventSchema,
            where: e.calendar_integration_id == ^integration.id and e.uid == "dup-uid"
          )
        )

      assert event.summary == "Last"
    end

    test "inserts a batch larger than the Postgres bind-parameter limit" do
      # Regression: a single insert_all over ~30 columns exceeds PostgreSQL's
      # 65,535 bind-parameter limit around ~2,200 rows. A busy calendar's
      # initial Google sync (2,500 events per page) can plausibly exceed that,
      # so upsert_batch must chunk. 3,000 rows would fail as one statement.
      user = insert(:user)
      integration = insert(:calendar_integration, user: user)

      batch =
        Enum.map(1..3000, fn n ->
          build_event_attrs(integration, %{uid: "bulk-#{n}", summary: "Event #{n}"})
        end)

      assert {:ok, 3000} = ProviderCalendarEventQueries.upsert_batch(batch)

      assert 3000 ==
               Repo.aggregate(
                 from(e in ProviderCalendarEventSchema,
                   where: e.calendar_integration_id == ^integration.id
                 ),
                 :count
               )
    end
  end

  describe "get_by_uid/2" do
    test "returns {:ok, event} when the uid exists for the integration" do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user)

      event =
        insert(:provider_calendar_event,
          calendar_integration: integration,
          uid: "get-by-uid-test"
        )

      assert {:ok, found} = ProviderCalendarEventQueries.get_by_uid(integration.id, event.uid)
      assert found.id == event.id
      assert found.uid == "get-by-uid-test"
    end

    test "returns {:error, :not_found} for a non-existent uid" do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user)

      assert {:error, :not_found} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "does-not-exist")
    end

    test "does not return an event belonging to a different integration" do
      user = insert(:user)
      int1 = insert(:calendar_integration, user: user)
      int2 = insert(:calendar_integration, user: user)

      event = insert(:provider_calendar_event, calendar_integration: int1)

      assert {:error, :not_found} = ProviderCalendarEventQueries.get_by_uid(int2.id, event.uid)
    end
  end

  describe "delete_by_uid/2" do
    test "deletes existing event" do
      event = insert(:provider_calendar_event)

      assert {:ok, :deleted} =
               ProviderCalendarEventQueries.delete_by_uid(
                 event.calendar_integration_id,
                 event.uid
               )

      refute Repo.get(ProviderCalendarEventSchema, event.id)
    end

    test "returns :not_found for non-existent uid" do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user)

      assert {:ok, :not_found} =
               ProviderCalendarEventQueries.delete_by_uid(integration.id, "nonexistent")
    end
  end

  describe "delete_by_uids/2" do
    test "returns {0, _} and deletes nothing for an empty list" do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user)
      insert(:provider_calendar_event, calendar_integration: integration, uid: "kept")

      assert 0 = ProviderCalendarEventQueries.delete_by_uids(integration.id, [])

      assert Repo.aggregate(
               from(e in ProviderCalendarEventSchema,
                 where: e.calendar_integration_id == ^integration.id
               ),
               :count
             ) == 1
    end

    test "deletes exactly the matching rows and returns the correct count" do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user)

      insert(:provider_calendar_event, calendar_integration: integration, uid: "delete-1")
      insert(:provider_calendar_event, calendar_integration: integration, uid: "delete-2")
      insert(:provider_calendar_event, calendar_integration: integration, uid: "keep")

      assert 2 =
               ProviderCalendarEventQueries.delete_by_uids(integration.id, [
                 "delete-1",
                 "delete-2"
               ])

      remaining =
        Repo.all(
          from(e in ProviderCalendarEventSchema,
            where: e.calendar_integration_id == ^integration.id
          )
        )

      assert [%{uid: "keep"}] = remaining
    end

    test "does not delete events belonging to a different integration" do
      user = insert(:user)
      int1 = insert(:calendar_integration, user: user)
      int2 = insert(:calendar_integration, user: user)

      insert(:provider_calendar_event, calendar_integration: int1, uid: "shared-uid")
      other = insert(:provider_calendar_event, calendar_integration: int2, uid: "shared-uid")

      assert 1 = ProviderCalendarEventQueries.delete_by_uids(int1.id, ["shared-uid"])

      assert Repo.get(ProviderCalendarEventSchema, other.id)
    end

    test "deletes all matching rows across chunks for a list larger than the chunk size" do
      # Regression: delete_by_uids must chunk the `in` list the same way
      # upsert_batch does, or it can exceed Postgres' 65,535 bind-parameter
      # limit. 1,200 uids exercises more than one chunk at the 1,000-row
      # chunk size.
      user = insert(:user)
      integration = insert(:calendar_integration, user: user)

      uids =
        integration
        |> insert_bulk_events(1200, &%{uid: "bulk-#{&1}"})
        |> Enum.map(& &1.uid)

      assert 1200 = ProviderCalendarEventQueries.delete_by_uids(integration.id, uids)

      assert Repo.aggregate(
               from(e in ProviderCalendarEventSchema,
                 where: e.calendar_integration_id == ^integration.id
               ),
               :count
             ) == 0
    end
  end

  describe "delete_by_provider_event_ids/2" do
    test "returns {0, _} and deletes nothing for an empty list" do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user)

      insert(:provider_calendar_event,
        calendar_integration: integration,
        provider_event_id: "kept"
      )

      assert 0 = ProviderCalendarEventQueries.delete_by_provider_event_ids(integration.id, [])

      assert Repo.aggregate(
               from(e in ProviderCalendarEventSchema,
                 where: e.calendar_integration_id == ^integration.id
               ),
               :count
             ) == 1
    end

    test "deletes exactly the matching rows and returns the correct count" do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user)

      insert(:provider_calendar_event,
        calendar_integration: integration,
        provider_event_id: "provider-delete-1"
      )

      insert(:provider_calendar_event,
        calendar_integration: integration,
        provider_event_id: "provider-delete-2"
      )

      insert(:provider_calendar_event,
        calendar_integration: integration,
        provider_event_id: "provider-keep"
      )

      assert 2 =
               ProviderCalendarEventQueries.delete_by_provider_event_ids(integration.id, [
                 "provider-delete-1",
                 "provider-delete-2"
               ])

      remaining =
        Repo.all(
          from(e in ProviderCalendarEventSchema,
            where: e.calendar_integration_id == ^integration.id
          )
        )

      assert [%{provider_event_id: "provider-keep"}] = remaining
    end

    test "does not delete events belonging to a different integration" do
      user = insert(:user)
      int1 = insert(:calendar_integration, user: user)
      int2 = insert(:calendar_integration, user: user)

      insert(:provider_calendar_event,
        calendar_integration: int1,
        provider_event_id: "shared-provider-id"
      )

      other =
        insert(:provider_calendar_event,
          calendar_integration: int2,
          provider_event_id: "shared-provider-id"
        )

      assert 1 =
               ProviderCalendarEventQueries.delete_by_provider_event_ids(int1.id, [
                 "shared-provider-id"
               ])

      assert Repo.get(ProviderCalendarEventSchema, other.id)
    end

    test "deletes all matching rows across chunks for a list larger than the chunk size" do
      # Regression: delete_by_provider_event_ids must chunk the `in` list the
      # same way upsert_batch does, or it can exceed Postgres' 65,535
      # bind-parameter limit. 1,200 ids exercises more than one chunk at the
      # 1,000-row chunk size.
      user = insert(:user)
      integration = insert(:calendar_integration, user: user)

      provider_event_ids =
        integration
        |> insert_bulk_events(1200, &%{provider_event_id: "provider-bulk-#{&1}"})
        |> Enum.map(& &1.provider_event_id)

      assert 1200 =
               ProviderCalendarEventQueries.delete_by_provider_event_ids(
                 integration.id,
                 provider_event_ids
               )

      assert Repo.aggregate(
               from(e in ProviderCalendarEventSchema,
                 where: e.calendar_integration_id == ^integration.id
               ),
               :count
             ) == 0
    end
  end

  describe "IntegrationCacheQueries.replace_cached_rows/4 with :all" do
    test "replaces all events for an integration" do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user)

      insert(:provider_calendar_event, calendar_integration: integration, uid: "old-1")
      insert(:provider_calendar_event, calendar_integration: integration, uid: "old-2")

      new_attrs = build_event_attrs(integration, %{uid: "new-1", summary: "Fresh"})

      assert {:ok, 1} =
               IntegrationCacheQueries.replace_cached_rows(integration.id, :all, [new_attrs])

      events =
        Repo.all(
          from(e in ProviderCalendarEventSchema,
            where: e.calendar_integration_id == ^integration.id
          )
        )

      assert [%{uid: "new-1", summary: "Fresh"}] = events
    end

    test "does not affect other integrations" do
      user = insert(:user)
      int1 = insert(:calendar_integration, user: user)
      int2 = insert(:calendar_integration, user: user)

      kept = insert(:provider_calendar_event, calendar_integration: int2, uid: "keep-me")
      insert(:provider_calendar_event, calendar_integration: int1, uid: "replace-me")

      new_attrs = build_event_attrs(int1, %{uid: "replacement"})
      {:ok, 1} = IntegrationCacheQueries.replace_cached_rows(int1.id, :all, [new_attrs])

      # int2's event is untouched
      assert Repo.get(ProviderCalendarEventSchema, kept.id)
    end
  end

  describe "IntegrationCacheQueries.replace_cached_rows/4 with a role" do
    # Exchange's two read paths each replace their own role's rows; a
    # replacement that reached the other role would delete them every cycle.
    test "replaces only the rows of that role" do
      integration = insert(:calendar_integration, user: insert(:user))

      insert(:provider_calendar_event,
        calendar_integration: integration,
        uid: "kept-display-row",
        role: "display_only"
      )

      insert(:provider_calendar_event,
        calendar_integration: integration,
        uid: "replaced-busy-row",
        role: "busy_only"
      )

      fresh = build_event_attrs(integration, %{uid: "fresh-busy-row", role: "busy_only"})

      assert {:ok, 1} =
               IntegrationCacheQueries.replace_cached_rows(
                 integration.id,
                 {:role, "busy_only"},
                 [fresh]
               )

      uids =
        Repo.all(
          from(e in ProviderCalendarEventSchema,
            where: e.calendar_integration_id == ^integration.id,
            order_by: e.uid,
            select: {e.uid, e.role}
          )
        )

      assert uids == [{"fresh-busy-row", "busy_only"}, {"kept-display-row", "display_only"}]
    end

    test "leaves a row written since the read began" do
      integration = insert(:calendar_integration, user: insert(:user))
      read_at = DateTime.utc_now()
      before = [updated_at: DateTime.add(read_at, -1), role: "display_only"]
      since = [updated_at: DateTime.add(read_at, 1), role: "display_only"]

      for {uid, attrs} <- [{"gone", before}, {"just-created", since}] do
        insert(
          :provider_calendar_event,
          [calendar_integration: integration, uid: uid] ++ attrs
        )
      end

      assert {:ok, 0} =
               IntegrationCacheQueries.replace_cached_rows(
                 integration.id,
                 {:role, "display_only"},
                 [],
                 read_at: read_at
               )

      assert {:error, :not_found} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "gone")

      assert {:ok, _row} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "just-created")
    end

    test "leaves the rows of a stretch of a calendar the read could not list" do
      integration = insert(:calendar_integration, user: insert(:user))
      from = ~U[2030-05-06 00:00:00Z]
      to = ~U[2030-05-07 00:00:00Z]

      within = [start_at: ~U[2030-05-06 09:00:00Z], end_at: ~U[2030-05-06 10:00:00Z]]
      after_it = [start_at: ~U[2030-05-07 09:00:00Z], end_at: ~U[2030-05-07 10:00:00Z]]

      all_day = [
        all_day: true,
        start_at: nil,
        end_at: nil,
        start_date: ~D[2030-05-05],
        end_date: ~D[2030-05-07]
      ]

      for {uid, calendar, times} <- [
            {"within", "crowded", within},
            {"all-day", "crowded", all_day},
            {"after", "crowded", after_it},
            {"other-calendar", "quiet", within}
          ] do
        insert(
          :provider_calendar_event,
          [
            calendar_integration: integration,
            uid: uid,
            role: "display_only",
            provider_calendar_id: calendar
          ] ++ times
        )
      end

      assert {:ok, 0} =
               IntegrationCacheQueries.replace_cached_rows(
                 integration.id,
                 {:role, "display_only"},
                 [],
                 unlisted: [{"crowded", from, to}]
               )

      assert Enum.sort(
               Repo.all(
                 from(e in ProviderCalendarEventSchema,
                   where: e.calendar_integration_id == ^integration.id,
                   select: e.uid
                 )
               )
             ) == ["all-day", "within"]
    end

    test "rejects a role the column's constraint would not admit" do
      integration = insert(:calendar_integration, user: insert(:user))

      assert_raise FunctionClauseError, fn ->
        IntegrationCacheQueries.replace_cached_rows(integration.id, {:role, "everything"}, [])
      end
    end
  end

  describe "from_calendar_event/1 round-trip via upsert" do
    test "stored and reloaded event equals original CalendarEvent on key fields" do
      alias Tymeslot.Integrations.Calendar.CalendarEvent
      alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema

      user = insert(:user)
      integration = insert(:calendar_integration, user: user)

      now = DateTime.utc_now(:microsecond)

      original =
        CalendarEvent.new!(%{
          uid: "roundtrip-uid-1",
          calendar_integration_id: integration.id,
          provider: :google,
          provider_calendar_id: "primary",
          provider_event_id: "provider-rt-1",
          all_day: false,
          start_at: now,
          end_at: DateTime.add(now, 3600, :second),
          transparency: :transparent,
          status: :tentative,
          visibility: :private,
          synced_at: now
        })

      attrs = ProviderCalendarEventSchema.from_calendar_event(original)
      assert {:ok, 1} = ProviderCalendarEventQueries.upsert_batch([attrs])

      {:ok, loaded} = ProviderCalendarEventQueries.get_by_uid(integration.id, original.uid)
      rehydrated = ProviderCalendarEventSchema.to_calendar_event(loaded)

      assert rehydrated.uid == original.uid
      assert rehydrated.provider == original.provider
      assert rehydrated.transparency == original.transparency
      assert rehydrated.status == original.status
      assert rehydrated.visibility == original.visibility
      assert rehydrated.provider_event_id == original.provider_event_id
    end
  end
end
