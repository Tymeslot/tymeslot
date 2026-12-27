defmodule Tymeslot.Integrations.Calendar.ProviderCalendarEventQueriesPruningTest do
  use Tymeslot.DataCase, async: true

  @moduletag :database
  @moduletag :queries

  alias Tymeslot.Integrations.Calendar.IntegrationCacheQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema

  describe "prune_ended_before/1" do
    # Pruned one integration at a time under its cache lock; the count is the
    # sum across all of them.
    test "prunes every integration's ended events and counts them all" do
      user = insert(:user)
      cutoff = ~U[2026-06-01 00:00:00Z]

      for integration <- [
            insert(:calendar_integration, user: user),
            insert(:calendar_integration, user: user)
          ],
          uid <- ["a", "b"] do
        insert(:provider_calendar_event,
          calendar_integration: integration,
          uid: uid,
          start_at: ~U[2026-05-01 10:00:00Z],
          end_at: ~U[2026-05-01 11:00:00Z]
        )
      end

      pruned = IntegrationCacheQueries.prune_ended_before(cutoff)
      assert Map.values(pruned) == [2, 2]
      assert Repo.aggregate(ProviderCalendarEventSchema, :count) == 0
    end

    test "deletes timed events that ended before cutoff" do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user)
      cutoff = ~U[2026-06-01 00:00:00Z]

      insert(:provider_calendar_event,
        calendar_integration: integration,
        start_at: ~U[2026-05-01 10:00:00Z],
        end_at: ~U[2026-05-01 11:00:00Z]
      )

      future =
        insert(:provider_calendar_event,
          calendar_integration: integration,
          start_at: ~U[2026-07-01 10:00:00Z],
          end_at: ~U[2026-07-01 11:00:00Z]
        )

      assert IntegrationCacheQueries.prune_ended_before(cutoff) == %{integration.id => 1}
      assert Repo.get(ProviderCalendarEventSchema, future.id)
    end

    test "deletes all-day events that ended before cutoff" do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user)
      cutoff = ~U[2026-06-01 00:00:00Z]

      insert(:provider_calendar_event,
        calendar_integration: integration,
        all_day: true,
        start_date: ~D[2026-04-01],
        end_date: ~D[2026-04-02],
        start_at: nil,
        end_at: nil
      )

      future =
        insert(:provider_calendar_event,
          calendar_integration: integration,
          all_day: true,
          start_date: ~D[2026-07-01],
          end_date: ~D[2026-07-02],
          start_at: nil,
          end_at: nil
        )

      assert IntegrationCacheQueries.prune_ended_before(cutoff) == %{integration.id => 1}
      assert Repo.get(ProviderCalendarEventSchema, future.id)
    end
  end

  describe "prune_inactive_integrations/0" do
    test "deletes events for inactive integrations" do
      user = insert(:user)
      active = insert(:calendar_integration, user: user, is_active: true)
      inactive = insert(:calendar_integration, user: user, is_active: false)

      kept = insert(:provider_calendar_event, calendar_integration: active)
      insert(:provider_calendar_event, calendar_integration: inactive)

      assert IntegrationCacheQueries.prune_inactive_integrations() == %{inactive.id => 1}
      assert Repo.get(ProviderCalendarEventSchema, kept.id)
    end

    test "keeps the events of a subscription and an Exchange mailbox" do
      for provider <- ~w(ics_url exchange) do
        inactive = insert(:calendar_integration, provider: provider, is_active: false)
        insert(:provider_calendar_event, calendar_integration: inactive, provider: provider)
      end

      assert IntegrationCacheQueries.prune_inactive_integrations() == %{}
      assert Repo.aggregate(ProviderCalendarEventSchema, :count) == 2
    end
  end
end
