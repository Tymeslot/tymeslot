defmodule Tymeslot.Workers.CalendarCachePruneWorker do
  @moduledoc """
  Daily maintenance job that prunes stale data from the calendar event cache.

  Two cleanup passes:
  1. **Old events** — removes events whose `end_at` falls before the oldest
     date any sync still reaches. A row outside that window will never be
     refreshed again, so it serves no purpose in the cache; a row inside it
     would be re-fetched on the next run, and deleting it only to write it
     back is churn.

     The cutoff is therefore derived from `Sync.window_past_days/0`
     rather than fixed, since every provider reads that far back. The grace
     period keeps the two bounds from meeting exactly, since they are
     computed at different times of day.
  2. **Inactive integrations** — removes events belonging to integrations the
     user has deactivated. These events are invisible in the UI and would only
     be cleaned up when the integration is fully deleted (via cascade), so
     pruning them proactively keeps the table lean. Once switched on again,
     the calendars are read in full
     (`CalendarIntegrationActivationQueries.require_full_read/1`). A subscribed feed or an
     Exchange mailbox keeps its events, which block again as soon as it is
     switched back on; the first pass still removes those that are over.

  After both, the rules and the attendee series entries
  (`Tymeslot.Meetings.AttendeeNotifications.SeriesEntries`) of the series
  and single events the cache no longer holds are forgotten. Their entries go
  only once every one of them has also ended, and was last written, before the
  cutoff, since a write to a whole series empties its cache until the next
  sync and marks its entries as written.
  """

  use Oban.Worker,
    queue: :calendar_integrations,
    max_attempts: 1,
    unique: [period: 86_400, states: [:available, :scheduled, :executing, :retryable, :suspended]]

  require Logger

  alias Tymeslot.Integrations.Calendar.IntegrationCacheQueries
  alias Tymeslot.Integrations.Calendar.SeriesRules
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntries

  @grace_days 30

  @impl Oban.Worker
  def perform(_job) do
    retention_days = retention_days()
    cutoff = DateTime.add(DateTime.utc_now(), -retention_days, :day)

    old = IntegrationCacheQueries.prune_ended_before(cutoff)
    inactive = IntegrationCacheQueries.prune_inactive_integrations()
    SeriesRules.forget_all_orphans()
    series_entries_count = SeriesEntries.forget_stale(cutoff)

    # A calendar losing many rows every night is one whose sync writes back
    # what is deleted here, which the totals alone cannot show.
    Enum.each(old, fn {integration_id, count} ->
      Logger.info("Old calendar events pruned",
        calendar_integration_id: integration_id,
        old_events_pruned: count
      )
    end)

    Logger.info("Calendar cache prune completed",
      old_events_pruned: total(old),
      inactive_events_pruned: total(inactive),
      series_entries_pruned: series_entries_count,
      retention_days: retention_days
    )

    :ok
  end

  defp total(pruned), do: pruned |> Map.values() |> Enum.sum()

  # Read at runtime rather than folded into a module attribute. Calling
  # `ProviderConfig` at compile time makes this worker a compile-time
  # dependency of it, and `mix xref graph --label compile-connected` is
  # budgeted at 25 edges; this one pushed it to 26.
  @spec retention_days() :: pos_integer()
  defp retention_days, do: Sync.window_past_days() + @grace_days
end
