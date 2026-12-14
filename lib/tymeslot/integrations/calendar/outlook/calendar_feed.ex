defmodule Tymeslot.Integrations.Calendar.Outlook.CalendarFeed do
  @moduledoc """
  The delta feeds an Outlook integration's cache is kept by: one per
  calendar it caches.

  `:default` is the feed of the account's default calendar,
  `/me/calendarView/delta`, whose link is `graph_delta_link`. Every other
  selected calendar, the account's own and the ones other people share with
  it, has a feed of its own, `{:calendar, id}`, reading
  `/me/calendars/{id}/calendarView/delta`, stored in `graph_calendar_feeds`
  under the calendar's id: its delta link (`"delta_link"`), when the
  bootstrap that issued it ran (`"bootstrapped_at"`), when its last read
  failed (`"failed_at"`, nil once one succeeds) and the copies of meetings
  it yielded to another feed (`"yielded"`, `Outlook.FeedHoldings`). Each
  feed's rows are filed under its calendar's id, but for the meetings
  another feed stands for.

  A calendar never bootstrapped has never been read. Its first bootstrap
  caches what it finds without reconciling the meetings linked to it
  (`first_read?/2`): what it would see as changed may have changed months
  ago, while nothing was reading the calendar, and acting on it now would
  move or cancel bookings and tell their guests. A feed whose link Graph
  stopped honouring keeps its entry, with no link, so its next bootstrap
  reconciles as the default feed's does.

  A calendar whose last read failed is not taken to be cached
  (`cached?/2`), so a reader that must not publish its busy time as free
  reads it live (`Outlook.UncachedCalendars`) until a read succeeds.

  Graph sends change notifications for the account's own calendars only
  (the integration's subscription on `me/events`), never for one shared
  under delegated permissions, so the shared ones are read when the
  scheduled sync runs, as every feed is.

  Calendar feeds run only once discovery has named the default calendar
  (`FeedCalendar.id/1`): before that, the default could be any of the
  selected calendars, and its events would be cached twice.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationWebhookQueries
  alias Tymeslot.Integrations.Calendar.CalendarSelectionQueries
  alias Tymeslot.Integrations.Calendar.HTTP
  alias Tymeslot.Integrations.Calendar.IntegrationCacheQueries
  alias Tymeslot.Integrations.Calendar.Outlook.FeedCalendar
  alias Tymeslot.Integrations.Calendar.Outlook.FeedHoldings
  alias Tymeslot.Integrations.Calendar.ProviderCalendarLabelQueries
  alias Tymeslot.Integrations.Calendar.Selection
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.SyncBroadcast

  @typedoc "A feed: the default calendar's, or another calendar's by its id."
  @type t :: :default | {:calendar, String.t()}

  @unnamed "primary"

  @doc """
  The feeds of the integration's selected calendars other than its default:
  none until discovery has named the default.
  """
  @spec calendar_feeds(CalendarIntegrationSchema.t()) :: [t()]
  def calendar_feeds(%CalendarIntegrationSchema{} = integration) do
    case FeedCalendar.id(integration) do
      @unnamed ->
        []

      default_id ->
        integration.calendar_list
        |> Selection.selected_calendars()
        |> Enum.map(& &1.id)
        |> Enum.reject(&(&1 in [nil, "", default_id]))
        |> Enum.uniq()
        |> Enum.map(&{:calendar, &1})
    end
  end

  @doc "The id of the calendar the feed's rows are filed under."
  @spec calendar_id(CalendarIntegrationSchema.t(), t()) :: String.t()
  def calendar_id(integration, :default), do: FeedCalendar.id(integration)
  def calendar_id(_integration, {:calendar, id}), do: id

  @doc "The Graph path a new delta read of the feed starts from."
  @spec delta_path(t()) :: String.t()
  def delta_path(:default), do: "/me/calendarView/delta"
  def delta_path({:calendar, id}), do: "/me/calendars/#{HTTP.segment(id)}/calendarView/delta"

  @doc "The feed's stored delta link, or nil when it has none."
  @spec link(CalendarIntegrationSchema.t(), t()) :: String.t() | nil
  def link(integration, :default), do: integration.graph_delta_link
  def link(integration, {:calendar, id}), do: stored(integration, id)["delta_link"]

  @doc """
  Whether the feed's next bootstrap is its first read of the calendar, and so
  caches without reconciling meetings (see the moduledoc). The default feed's
  never is.
  """
  @spec first_read?(CalendarIntegrationSchema.t(), t()) :: boolean()
  def first_read?(_integration, :default), do: false

  def first_read?(integration, {:calendar, id}),
    do: not Map.has_key?(stored(integration, id) || %{}, "bootstrapped_at")

  @doc """
  When the bootstrap that issued the feed's link ran, or nil when that is
  not recorded.
  """
  @spec bootstrapped_at(CalendarIntegrationSchema.t(), t()) :: DateTime.t() | nil
  def bootstrapped_at(integration, :default), do: integration.last_full_sync_at

  def bootstrapped_at(integration, {:calendar, id}) do
    with value when is_binary(value) <- stored(integration, id)["bootstrapped_at"],
         {:ok, at, _offset} <- DateTime.from_iso8601(value) do
      at
    else
      _unrecorded -> nil
    end
  end

  @doc """
  Stores `link`, the delta link a delta read of the feed ended with. Nil
  clears it, so that the next read bootstraps the feed again.

  A calendar feed is written only while it is stored: one dropped during
  the read (`drop_unselected/1`) stays dropped, so that the calendar, once
  selected again, is read afresh and silently (`first_read?/2`) rather than
  from where this read left off.
  """
  @spec store_link(CalendarIntegrationSchema.t(), t(), String.t() | nil) ::
          :ok | {:error, Ecto.Changeset.t()}
  def store_link(integration, :default, link) do
    case CalendarIntegrationWebhookQueries.update_delta_link(integration, link) do
      {:ok, _updated} -> :ok
      {:error, _changeset} = error -> error
    end
  end

  def store_link(integration, {:calendar, id}, link),
    do:
      CalendarIntegrationWebhookQueries.put_calendar_feed(
        integration,
        id,
        %{"delta_link" => link, "failed_at" => nil},
        existing_only: true
      )

  @doc """
  Records that a read of the calendar feed `feed` failed just now, so the
  calendar is not taken to be cached (`cached?/2`) until one succeeds.
  """
  @spec mark_failed(CalendarIntegrationSchema.t(), {:calendar, String.t()}) :: :ok
  def mark_failed(integration, {:calendar, id}) do
    CalendarIntegrationWebhookQueries.put_calendar_feed(integration, id, %{
      "failed_at" => DateTime.to_iso8601(DateTime.utc_now(:second))
    })
  end

  @doc """
  Stores the delta link a bootstrap of the calendar feed `feed` ended with,
  and that it ran now. The default feed's is stored with its subscription
  (`Outlook.GraphSubscription.bootstrap_sync/2`).

  Stored only while the calendar is still selected, read from the row under
  the lock a change of selection takes (`CalendarSelectionQueries`): a feed
  deselected, and dropped (`drop_unselected/1`), during the read stays
  dropped, so that the calendar, once selected again, is read afresh and
  silently (`first_read?/2`) rather than from where this read left off. A
  deselection that comes after the write finds the feed to drop.
  """
  @spec store_bootstrap(CalendarIntegrationSchema.t(), {:calendar, String.t()}, String.t() | nil) ::
          :ok
  def store_bootstrap(integration, {:calendar, id} = feed, link) do
    _stored_or_skipped =
      CalendarSelectionQueries.with_locked_stored(integration.id, fn row ->
        if feed in calendar_feeds(row) do
          {:ok,
           CalendarIntegrationWebhookQueries.put_calendar_feed(row, id, %{
             "delta_link" => link,
             "bootstrapped_at" => DateTime.to_iso8601(DateTime.utc_now(:second)),
             "failed_at" => nil
           })}
        else
          {:ok, :deselected}
        end
      end)

    :ok
  end

  @doc """
  Files the rows with `uids`, which a read of the feed just returned, under
  its calendar. For the default feed, every row still filed under
  `"primary"` too (`FeedCalendar.relabel/2`).
  """
  @spec relabel(CalendarIntegrationSchema.t(), t(), [String.t()]) :: non_neg_integer()
  def relabel(integration, :default, uids), do: FeedCalendar.relabel(integration, uids)

  def relabel(integration, {:calendar, id}, uids),
    do: ProviderCalendarLabelQueries.relabel(integration.id, id, uids, [])

  @doc """
  Which cached rows are the feed's, as the stubs it retries are scoped
  (`Outlook.OccurrenceStubs.unresolved/3`): a calendar feed's are the rows
  filed under its calendar, the default feed's every row but those.
  """
  @spec rows(CalendarIntegrationSchema.t(), t()) ::
          {:only, String.t()} | {:except, [String.t()]}
  def rows(integration, :default),
    do: {:except, Enum.map(calendar_feeds(integration), fn {:calendar, id} -> id end)}

  def rows(_integration, {:calendar, id}), do: {:only, id}

  @doc """
  Whether the calendar `calendar_id` of the integration is cached by a feed
  of its own: it has a stored delta link, and its last read did not fail.
  """
  @spec cached?(CalendarIntegrationSchema.t() | map(), String.t()) :: boolean()
  def cached?(integration, calendar_id) do
    case stored(integration, calendar_id) do
      %{"delta_link" => link} = entry when is_binary(link) -> is_nil(entry["failed_at"])
      _uncached -> false
    end
  end

  @doc """
  Forgets the feeds of the calendars no longer selected, and drops the rows
  they cached: the rows go first, so that a failure leaves the feed to be
  forgotten on the next run. A row of a meeting another selected feed holds
  a copy of is handed to that feed instead (`FeedHoldings.release/2`). The
  rows are not deletions: no meeting is reconciled, and the organiser's
  choices on them stay, for the calendar may be selected again.
  """
  @spec drop_unselected(CalendarIntegrationSchema.t()) :: :ok | {:error, term()}
  def drop_unselected(%CalendarIntegrationSchema{} = integration) do
    kept = Enum.map(calendar_feeds(integration), fn {:calendar, id} -> id end)

    case Map.keys(feeds(integration)) -- kept do
      [] -> :ok
      dropped -> drop(integration, dropped)
    end
  end

  defp drop(integration, calendar_ids) do
    FeedHoldings.release(integration, calendar_ids)

    case IntegrationCacheQueries.replace_cached_rows(
           integration.id,
           {:calendars, calendar_ids},
           []
         ) do
      {:ok, _count} ->
        CalendarIntegrationWebhookQueries.drop_calendar_feeds(integration, calendar_ids)
        Sync.invalidate_cache_for_user(integration)
        SyncBroadcast.broadcast_cache_update(integration.user_id, [])
        :ok

      {:error, reason} = error ->
        Logger.warning("Outlook calendar feeds could not be dropped",
          calendar_integration_id: integration.id,
          error: LogFormat.reason(reason)
        )

        error
    end
  end

  defp stored(integration, calendar_id), do: Map.get(feeds(integration), calendar_id)

  defp feeds(integration), do: Map.get(integration, :graph_calendar_feeds) || %{}
end
