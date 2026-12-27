defmodule Tymeslot.Integrations.Calendar.CalDAV.Sync.FreeBusyRefresh do
  @moduledoc """
  Refreshes the busy periods of the calendars shared as busy times only.

  Such a calendar has no events to mirror: its busy periods, read through the
  free-busy-query REPORT, are cached `busy_only` under its path so the
  published feed and the availability audit see what the booking page does. A
  well-formed answer with no periods empties them.

  A refused or unreadable answer leaves the last periods in place, and is
  reported as this calendar's own failure rather than one reconnecting could
  fix. The booking page reads the calendar itself, and offers no times while
  it cannot (`Runtime.EventFetcher`). A 403 here means the share narrowed or
  was revoked, not that the credentials are bad, so it is reported as a
  refused calendar too (`ReadRefusal.Reads`). A 401 is the account's credentials, as
  on any other read, and a cache write that fails is this sync's own failure;
  both travel back as they are.

  A calendar that stopped being free/busy only (the share was widened, or it
  was deselected or removed) is no longer read this way, so the busy periods
  cached for it are dropped in the same run. The ordinary sync writes no
  `busy_only` rows for a CalDAV calendar, so nothing else is.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalDAV.Events, as: CalDAVEvents
  alias Tymeslot.Integrations.Calendar.CalDAV.FreeBusy
  alias Tymeslot.Integrations.Calendar.EventRole
  alias Tymeslot.Integrations.Calendar.ReadRefusal.Reads
  alias Tymeslot.Integrations.Calendar.Sync, as: CalendarSync
  alias Tymeslot.Integrations.Shared.FailureLevel

  @doc """
  Refreshes the calendars at `paths`, every one the integration has shared as
  busy times only, and says which of them the server refused.
  """
  @spec run(struct(), map(), [String.t()]) :: {:ok | {:error, term()}, Reads.t()}
  def run(integration, client, paths) do
    case clear_widened(integration, paths) do
      :ok -> read(integration, client, paths)
      {:error, _reason} = error -> {error, Reads.unanswered(paths)}
    end
  end

  defp clear_widened(integration, free_busy) do
    case CalendarSync.drop_role_except(integration, EventRole.busy_only(), free_busy) do
      {:ok, _count} ->
        :ok

      {:error, reason} = error ->
        log_failure(integration, "free/busy cache write", reason)
        error
    end
  end

  defp read(_integration, _client, []), do: {:ok, Reads.none()}

  defp read(integration, client, paths) do
    {range_start, range_end} = CalendarSync.window()
    synced_at = DateTime.utc_now()

    Enum.reduce_while(paths, {:ok, Reads.unanswered(paths)}, fn path, {outcome, reads} ->
      case CalDAVEvents.fetch_free_busy(client, path, range_start, range_end, quiet: true) do
        {:ok, periods} ->
          periods
          |> FreeBusy.to_cached_events(integration.id, path, synced_at)
          |> then(&store(integration, path, &1))
          |> continue(outcome, answered(reads, path))

        {:error, :unauthorized} = error ->
          log_failure(integration, "free/busy refresh", :unauthorized)
          {:halt, {error, Reads.unanswered(paths)}}

        {:error, reason} ->
          log_failure(integration, "free/busy refresh", reason)
          {:cont, {first_unreadable(outcome, reason), refused(reads, path, reason)}}
      end
    end)
  end

  defp continue(:ok, outcome, reads), do: {:cont, {outcome, reads}}
  defp continue({:error, _reason} = error, _outcome, reads), do: {:halt, {error, reads}}

  defp first_unreadable(:ok, reason), do: {:error, {:free_busy_unreadable, reason}}
  defp first_unreadable(earlier, _reason), do: earlier

  defp answered(reads, path), do: %{reads | unanswered: List.delete(reads.unanswered, path)}

  defp refused(reads, path, :forbidden),
    do: %{answered(reads, path) | refused: reads.refused ++ [path]}

  defp refused(reads, _path, _reason), do: reads

  defp store(integration, path, events) do
    case CalendarSync.full_refresh_for_calendar(
           integration,
           path,
           EventRole.busy_only(),
           events
         ) do
      {:ok, _count} ->
        :ok

      {:error, reason} = error ->
        log_failure(integration, "free/busy cache write", reason)
        error
    end
  end

  defp log_failure(integration, phase, reason) do
    Logger.log(FailureLevel.of(reason), "CalDAV sync failed",
      calendar_integration_id: integration.id,
      phase: phase,
      error: LogFormat.reason(reason)
    )
  end
end
