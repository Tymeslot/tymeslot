defmodule Tymeslot.CalendarGrid.DeletionAddress do
  @moduledoc """
  Where a delete of a calendar-grid event reaches the provider: the options
  `Calendar.Events.delete_confirmed/3` takes for it, what the cached rows lose
  once it succeeds, and the ref that looks the event up wherever it is now.

  A series member is addressed from its cached row alone, which is what says
  which occurrence and series it is (see `Tymeslot.CalendarGrid.EventDeletion`
  for how each provider family deletes one).
  """

  alias Tymeslot.Integrations.Calendar.Events, as: CalendarEvents
  alias Tymeslot.Integrations.Calendar.Recurrence.Occurrence
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesIdentity

  @typedoc """
  What the cached rows lose once the provider has deleted: `:single` or
  `:occurrence`, the event's own row; `{:caldav_occurrence, href, document}`,
  the occurrence's row, with the resource's new document on its siblings (all
  of them when `nil`, the resource having been deleted); a series address
  (`{:master, master_id}` or `{:resource, href}`), every row of the series.
  """
  @type removal ::
          :single
          | :occurrence
          | {:caldav_occurrence, String.t(), String.t() | nil}
          | Occurrence.series_address()

  @doc """
  The delete options for `event` outside any series: both halves of its
  address, its own id and the calendar it is on. Without the calendar a
  Google or Outlook delete could only address the integration's default
  booking calendar, so an event on any other one would 404. Given its cached
  row `stored`, the start the row records goes in `lookup:` too, narrowing
  the search for an event moved since the sync (`Provider.event_ref/0`).
  """
  @spec single(map(), map()) :: keyword()
  def single(event, stored \\ %{}) do
    compact(
      provider_event_id: Map.get(event, :provider_event_id),
      calendar_id: Map.get(event, :provider_calendar_id),
      lookup: start_lookup(stored)
    )
  end

  defp start_lookup(stored) do
    case Map.get(stored, :start_at) || Map.get(stored, :start_date) do
      nil -> nil
      start -> %{start: start}
    end
  end

  @doc """
  The delete options and the `removal` for the series member `stored` (its
  cached row) in `scope`, `lookup:` included, or why it cannot be addressed:
  `:unaddressable_occurrence` or `:unaddressable_series` when the row does
  not say which occurrence or series it is.
  """
  @spec series(:provider_ids | :caldav, :occurrence | :series, map()) ::
          {:ok, keyword(), removal()} | {:error, term()}
  def series(family, scope, stored) do
    with {:ok, opts, removal} <- series_delete(family, scope, stored),
         do: {:ok, [lookup: series_lookup(scope, stored)] ++ opts, removal}
  end

  @doc """
  The ref `CalendarEvents.locate/2` finds `event` by, as its delete in
  `scope` would after a `:not_found`, read from the cached row as the delete
  reads it. `{:error, reason}` for an event the delete would refuse to
  address.
  """
  @spec lookup_ref(map(), :occurrence | :series) :: {:ok, map()} | {:error, term()}
  def lookup_ref(%{uid: uid} = event, scope) do
    stored = Occurrence.cached_row(event)

    case Occurrence.series_family(stored) do
      :single ->
        {:ok, CalendarEvents.lookup_ref(uid, single(event, stored))}

      :unsupported ->
        {:error, :recurring_event}

      family ->
        with {:ok, opts, _removal} <- series(family, scope, stored),
             do: {:ok, CalendarEvents.lookup_ref(uid, opts)}
    end
  end

  # A series moved to another calendar is found by its own UID, which an
  # occurrence's row is not cached under. An unknown series UID stays nil in
  # the lookup rather than falling back to the occurrence's, whose absence
  # would pass for the series'; the provider then answers `:unconfirmed`.
  defp series_lookup(scope, stored) do
    master_id = Map.get(stored, :recurring_event_id)
    uid = SeriesIdentity.series_uid(stored) || if(master_id in [nil, ""], do: stored.uid)
    lookup = %{uid: uid, ical_uid: uid}

    if scope == :occurrence, do: Map.put(lookup, :series_master_id, master_id), else: lookup
  end

  defp series_delete(:provider_ids, :occurrence, %{recurring_event_id: master_id} = stored)
       when is_binary(master_id) and master_id != "",
       do: {:ok, provider_ids_opts(stored, stored.provider_event_id), :occurrence}

  # A row naming no master is the master itself, whose id would take the whole
  # series.
  defp series_delete(:provider_ids, :occurrence, _stored),
    do: {:error, :unaddressable_occurrence}

  # The whole series goes by the address that names it: the master's id, or
  # the resource's href.
  defp series_delete(_family, :series, stored) do
    with {:ok, {_kind, id} = address} <- Occurrence.series_address(stored),
         do: {:ok, provider_ids_opts(stored, id), address}
  end

  defp series_delete(:caldav, :occurrence, %{provider_event_id: href} = stored)
       when is_binary(href) and href != "",
       do: caldav_occurrence_delete(stored, href)

  defp series_delete(:caldav, :occurrence, _stored), do: {:error, :unaddressable_occurrence}

  defp caldav_occurrence_delete(stored, href) do
    with {:ok, key} <- Occurrence.occurrence_key(stored) do
      occurrence = %{
        href: href,
        key: key,
        timezone: Map.get(stored, :timezone),
        document: Map.get(stored, :raw_ical),
        etag: Map.get(stored, :etag)
      }

      {:ok, [provider_event_id: href, occurrence: occurrence], {:caldav_occurrence, href, nil}}
    end
  end

  defp provider_ids_opts(stored, provider_event_id),
    do:
      compact(
        provider_event_id: provider_event_id,
        calendar_id: Map.get(stored, :provider_calendar_id)
      )

  defp compact(opts), do: Enum.reject(opts, fn {_key, value} -> is_nil(value) end)
end
