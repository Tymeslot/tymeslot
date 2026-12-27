defmodule Tymeslot.Integrations.Calendar.CalDAV.Sync.State do
  @moduledoc """
  Persistence of a CalDAV integration's sync bookkeeping.

  These columns record where a sync got to: `caldav_sync_tokens` (per
  calendar path, a `DAV:sync-token` on Tier 1 or a `getctag` value on Tier 2),
  `caldav_sync_timezone` (the owner's zone those reads were made in),
  `caldav_sync_tier`, and the `last_external_sync_at` / `last_full_sync_at`
  timestamps.

  Every write here is best-effort. Losing a bookkeeping write costs at most one
  redundant full fetch on the next cycle, whereas failing the job would discard
  event data that has already been reconciled into the database. So a failed
  update logs and reports success; only the *event* write path can fail a sync.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalDAV.Sync.SyncTokenQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries

  @doc """
  Records the detected sync tier and returns the updated integration.

  Tier detection is one-shot, so the caller needs the updated struct to sync
  with in the same run. If the write fails the tier is still applied in memory:
  the detection already happened and re-probing within the same run would be
  wasted work.
  """
  @spec put_tier(struct(), pos_integer()) :: struct()
  def put_tier(integration, tier) do
    case CalendarIntegrationQueries.update_sync_state(integration, %{caldav_sync_tier: tier}) do
      {:ok, updated} ->
        updated

      {:error, changeset} ->
        Logger.warning("Failed to persist CalDAV sync tier",
          calendar_integration_id: integration.id,
          error: LogFormat.reason(changeset)
        )

        %{integration | caldav_sync_tier: tier}
    end
  end

  @doc """
  The integration as it is to be synced for an owner in `timezone`.

  An event that names no zone is placed on its owner's clock, so once the
  owner changes their timezone every such event cached takes place at another
  time, though nothing on the server has changed and no token would ever name
  it. Every path's token is forgotten then, and this sync reads each calendar
  in full.
  """
  @spec follow_timezone(struct(), String.t()) :: struct()
  def follow_timezone(%{caldav_sync_timezone: timezone} = integration, timezone), do: integration

  def follow_timezone(integration, timezone) do
    integration = forget_tokens_of_another_zone(integration)

    case CalendarIntegrationQueries.update_sync_state(integration, %{
           caldav_sync_timezone: timezone
         }) do
      {:ok, updated} ->
        updated

      {:error, changeset} ->
        Logger.warning("Failed to persist the timezone of a CalDAV sync",
          calendar_integration_id: integration.id,
          error: LogFormat.reason(changeset)
        )

        integration
    end
  end

  defp forget_tokens_of_another_zone(%{caldav_sync_timezone: nil} = integration), do: integration

  defp forget_tokens_of_another_zone(integration) do
    SyncTokenQueries.clear_caldav_sync_tokens(integration)
    %{integration | caldav_sync_tokens: %{}}
  end

  @doc """
  Stamps the sync as having completed, optionally updating tracking columns.

  `last_external_sync_at` is always refreshed. The recognised options are
  `:sync_token`, `:clear_sync_tokens`, `:last_full_sync_at` and `:sync_tier`;
  an option that is absent leaves its column untouched, which is how a Tier 1
  failure keeps the previous sync token rather than advancing past changes it
  never applied.

  `:sync_token` is a `{calendar_path, token}` pair, and a `nil` token forgets
  that path's token. `clear_sync_tokens: true` forgets every path's at once.

  This records bookkeeping and nothing else. It does not touch the
  integration's health streak: it runs per path and per tier step rather than
  once per job, so on a multi-calendar integration a first calendar syncing
  normally would clear the streak that a second calendar's repeated failure
  had just added, and the badge could never reach the threshold that raises
  it. `SyncCalDavCalendarWorker` owns that signal at the job boundary, where
  every other provider's worker puts it.
  """
  @spec put(struct(), keyword()) :: :ok
  def put(integration, opts) do
    put_sync_tokens(integration, opts)

    attrs =
      %{last_external_sync_at: DateTime.utc_now(:second)}
      |> maybe_put(opts, :last_full_sync_at, :last_full_sync_at)
      |> maybe_put(opts, :sync_tier, :caldav_sync_tier)

    case CalendarIntegrationQueries.update_sync_state(integration, attrs) do
      {:ok, _updated} ->
        :ok

      {:error, changeset} ->
        Logger.warning("Failed to persist CalDAV sync state",
          calendar_integration_id: integration.id,
          error: LogFormat.reason(changeset)
        )

        :ok
    end
  end

  @doc """
  The stored sync token for one calendar path, or `nil` when it has none.
  """
  @spec sync_token(struct(), String.t()) :: String.t() | nil
  def sync_token(integration, path), do: Map.get(integration.caldav_sync_tokens || %{}, path)

  defp put_sync_tokens(integration, opts) do
    case {opts[:clear_sync_tokens], opts[:sync_token]} do
      {true, _token} ->
        SyncTokenQueries.clear_caldav_sync_tokens(integration)

      {_clear, {path, token}} ->
        SyncTokenQueries.put_caldav_sync_token(integration, path, token)

      _neither ->
        :ok
    end
  end

  defp maybe_put(attrs, opts, opt_key, attr_key) do
    case Keyword.fetch(opts, opt_key) do
      {:ok, value} -> Map.put(attrs, attr_key, value)
      :error -> attrs
    end
  end
end
