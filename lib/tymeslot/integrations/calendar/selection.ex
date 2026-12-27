defmodule Tymeslot.Integrations.Calendar.Selection do
  @moduledoc """
  Business logic for calendar discovery/selection merging and preparing params
  for persistence.
  """

  alias Tymeslot.Availability
  alias Tymeslot.Integrations.Calendar.BookingEligibility
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationLockQueries
  alias Tymeslot.Integrations.Calendar.CalendarSelectionQueries
  alias Tymeslot.Integrations.Calendar.EventSelection
  alias Tymeslot.Integrations.Calendar.IntegrationWrites
  alias Tymeslot.Integrations.Calendar.Outlook.UncachedCalendars
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.RemovedCalendars
  alias Tymeslot.Utils.UriUtils

  @doc """
  Build the params fragment based on selected calendar paths and discovered items.

  - selected_paths: list of strings
  - discovered: list of calendars with at least path/name/type keys (string or atom keys)

  Returns a map suitable for merging into creation/update params:
    %{calendar_paths: ["a", "b", "c"], calendar_list: [%CalendarEntry{...}]}
  """
  @spec prepare_selected_params([String.t()], list()) ::
          %{required(String.t()) => [String.t()] | [CalendarEntry.t()]}
  def prepare_selected_params(selected_paths, discovered) when is_list(selected_paths) do
    calendar_paths = selected_paths

    selected_calendar_info =
      discovered
      |> Enum.map(&CalendarEntry.normalize/1)
      |> Enum.map(&CalendarEntry.with_defaults/1)
      |> Enum.filter(fn entry ->
        # Match against either path or id — CalDAV discovery emits only `id`
        # (the href), so a path-only filter would silently drop those entries.
        path_in_selected?(entry.path, selected_paths)
      end)
      |> Enum.map(&%{&1 | selected: true})

    %{"calendar_paths" => calendar_paths, "calendar_list" => selected_calendar_info}
  end

  @doc """
  Merge discovered calendars with an existing list of selections.

  A calendar already in `existing_list` keeps the owner's choices, whether it
  is selected and whether it blocks availability. A new one arrives
  deselected, with the blocking default its discovery gave it, but for
  another person's calendar (`CalendarEntry.own?/1`), which arrives not
  blocking either: that person's busy time must not take slots from the
  owner's booking page until the owner chooses it.
  """
  @spec unify_discovered_with_existing(list(), list()) :: [CalendarEntry.t()]
  def unify_discovered_with_existing(discovered, existing_list) do
    existing_map = build_existing_selection_map(existing_list)

    discovered
    |> Enum.map(&CalendarEntry.normalize/1)
    # CalDAV's XML discovery only emits `id` (the href). Fall back so we
    # always persist a usable path rather than `null`.
    |> Enum.map(&CalendarEntry.with_defaults/1)
    |> Enum.map(fn entry ->
      case lookup_choices(existing_map, [entry.path, entry.id]) do
        nil -> switched_off(entry)
        choices -> Map.merge(entry, choices)
      end
    end)
  end

  defp switched_off(entry) do
    if CalendarEntry.own?(entry),
      do: %{entry | selected: false},
      else: %{entry | selected: false, blocks_availability: false}
  end

  @doc """
  `calendar_list` with each calendar that `existing_list` already knows
  keeping the owner's blocking choice, for a write that rebuilds the list
  from a fresh discovery with a selection made anew (a reconnect). A
  calendar `existing_list` does not know keeps the default its discovery
  gave it.
  """
  @spec carry_blocking_choices([CalendarEntry.t()], list() | nil) :: [CalendarEntry.t()]
  def carry_blocking_choices(calendar_list, existing_list) do
    existing_map = build_existing_selection_map(existing_list || [])

    Enum.map(calendar_list, fn entry ->
      case lookup_choices(existing_map, [entry.path, entry.id]) do
        nil -> entry
        %{blocks_availability: blocks} -> %{entry | blocks_availability: blocks}
      end
    end)
  end

  defp build_existing_selection_map(existing) do
    Enum.reduce(existing, %{}, fn cal, acc ->
      entry = CalendarEntry.normalize(cal)
      choices = Map.take(entry, [:selected, :blocks_availability])

      acc
      |> maybe_put(entry.path, choices)
      |> maybe_put(entry.id, choices)
      |> maybe_put_decoded(entry.path, choices)
      |> maybe_put_decoded(entry.id, choices)
    end)
  end

  defp path_in_selected?(path, selected_paths) do
    Enum.any?(selected_paths, &UriUtils.uri_safe_match?(path, &1))
  end

  # Looks up the stored choices for a calendar identified by any of the given
  # keys (tried in order, each also percent-decoded), or nil for a calendar
  # the existing list does not know.
  defp lookup_choices(existing_map, keys) do
    keys
    |> Enum.flat_map(fn
      nil -> []
      key -> [key, UriUtils.safe_decode(key)]
    end)
    |> Enum.find_value(&Map.get(existing_map, &1))
  end

  defp maybe_put(acc, nil, _val), do: acc
  defp maybe_put(acc, key, val), do: Map.put(acc, key, val)

  defp maybe_put_decoded(acc, nil, _val), do: acc

  defp maybe_put_decoded(acc, key, val) do
    decoded = UriUtils.safe_decode(key)
    if decoded == key, do: acc, else: Map.put(acc, decoded, val)
  end

  @doc """
  Merges freshly `discovered` calendars into the integration's selection and
  persists the result, returning the updated integration and the merged list.

  The merge is made against the row as it stands once discovery is back, not
  against the struct discovery started from: discovery spends seconds on the
  network, and a calendar the owner ticked or unticked meanwhile must keep
  their choice. A merge that would empty a selection that was not empty
  keeps the stored list instead (see `keep_selection_if_emptied/2`).

  A selected calendar the discovery no longer returns is dropped from the
  list, and so recorded as removed and emailed about (see
  `Tymeslot.Integrations.Calendar.RemovedCalendars`). A discovery that
  failed never reaches this function.
  """
  @spec persist_discovered(
          Tymeslot.Integrations.Calendar.CalendarIntegrationSchema.t(),
          list()
        ) ::
          {:ok,
           {Tymeslot.Integrations.Calendar.CalendarIntegrationSchema.t(), [CalendarEntry.t()]}}
          | {:error, any()}
  def persist_discovered(%{id: id}, discovered) do
    result =
      CalendarSelectionQueries.with_locked(id, fn fresh ->
        merged =
          fresh
          |> against_listed_mailboxes(discovered)
          |> unify_discovered_with_existing(fresh.calendar_list)
          |> keep_selection_if_emptied(fresh.calendar_list)

        with {:ok, updated} <- write_selection(fresh, calendar_list_attrs(merged)) do
          {:ok, {updated, merged, blocking_ids(fresh.calendar_list) != blocking_ids(merged)}}
        end
      end)

    case result do
      # A calendar that stopped blocking (gone from the provider) frees its
      # slots at once rather than after the cache expires.
      {:ok, {updated, merged, blocking_changed?}} ->
        if blocking_changed?, do: invalidate_after_commit({:ok, updated})
        {:ok, {updated, merged}}

      error ->
        error
    end
  end

  @doc """
  For an Exchange integration, `discovered` measured against the other
  people's mailboxes the integration lists: a calendar of a mailbox not on
  the list is left out, and the stored calendars of a listed mailbox that
  `discovered` holds nothing of are appended as stored. Any other provider's
  `discovered` is returned as it is.

  Measured against the locked row, a discovery that was on the network while
  the list changed (`Exchange.DelegatedMailboxUpdate`) brings back no
  calendar of a mailbox taken off it, and records none of a mailbox added to
  it as gone from the server. A reconnect, whose discovery reads the login's
  own mailbox alone, keeps every listed mailbox's calendars the same way. A
  listed mailbox the server refuses fails a discovery that asks about it as a
  whole, so it never reaches here.

  A discovered calendar of another mailbox that comes back without its
  owner's name keeps the name stored for it: the directory lookup behind the
  name can fail on its own without failing discovery (`Exchange.MailboxNames`),
  and one failed lookup should not relabel the calendar by its address.
  """
  @spec against_listed_mailboxes(
          Tymeslot.Integrations.Calendar.CalendarIntegrationSchema.t(),
          list()
        ) :: list()
  def against_listed_mailboxes(integration, discovered) do
    if ProviderConfig.ews?(integration.provider) do
      listed = MapSet.new(integration.delegated_mailboxes || [])

      stored =
        Enum.map(
          integration.calendar_list || [],
          &(&1 |> CalendarEntry.normalize() |> CalendarEntry.with_defaults())
        )

      stored_names = stored_owner_names(stored)

      discovered =
        discovered
        |> Enum.filter(&(owner(&1) in [nil | MapSet.to_list(listed)]))
        |> Enum.map(&keep_stored_owner_name(&1, stored_names))

      read = MapSet.new(discovered, &owner/1)

      unread =
        Enum.filter(
          stored,
          &(MapSet.member?(listed, owner(&1)) and not MapSet.member?(read, owner(&1)))
        )

      discovered ++ unread
    else
      discovered
    end
  end

  defp stored_owner_names(stored) do
    for %CalendarEntry{owner_name: name} = entry <- stored,
        owner(entry) != nil and is_binary(name) and String.trim(name) != "",
        into: %{},
        do: {{entry.id, owner(entry)}, name}
  end

  defp keep_stored_owner_name(calendar, stored_names) do
    entry = CalendarEntry.normalize(calendar)

    case {entry.owner_name, Map.get(stored_names, {entry.id, owner(entry)})} do
      {nil, name} when is_binary(name) -> %{entry | owner_name: name}
      _named_or_unknown -> calendar
    end
  end

  defp owner(calendar) do
    case CalendarEntry.normalize(calendar).owner_address do
      address when address in [nil, ""] -> nil
      address -> String.downcase(address)
    end
  end

  defp blocking_ids(calendar_list),
    do: calendar_list |> blocking_calendars() |> Enum.map(& &1.id) |> Enum.sort()

  # `calendar_paths` is derived from the `selected` flags on `calendar_list`, so
  # a re-discovery that matches nothing — an empty result, or a server that
  # changed the shape of the hrefs it returns — silently deselects everything
  # and leaves the integration syncing no calendars at all. Discovery is
  # triggered by opening a meeting-type form, so this can happen without the
  # owner touching their calendar settings. Keep the stored list whenever the
  # merge would empty a selection that was not empty before; deselecting every
  # calendar deliberately still works, because that goes through
  # `persist_calendar_list/2` directly rather than through discovery.
  defp keep_selection_if_emptied(merged, existing) do
    if derive_selected_paths(merged) == [] and derive_selected_paths(List.wrap(existing)) != [] do
      existing
    else
      merged
    end
  end

  @doc """
  Deselects the calendars `calendar_ids` of `integration` that the provider
  answered as gone (HTTP 404), on the row as it stands, recording them as
  removed and scheduling the email about them in the same transaction (see
  `Tymeslot.Integrations.Calendar.RemovedCalendars`). A calendar that stopped
  blocking frees its slots at once.
  """
  @spec deselect_missing(
          Tymeslot.Integrations.Calendar.CalendarIntegrationSchema.t(),
          [String.t()]
        ) ::
          {:ok, Tymeslot.Integrations.Calendar.CalendarIntegrationSchema.t()}
          | {:error, Ecto.Changeset.t() | :not_found | term()}
  def deselect_missing(%{id: id}, calendar_ids) do
    ids = MapSet.new(calendar_ids)

    id
    |> CalendarSelectionQueries.with_locked(fn fresh ->
      calendar_list =
        Enum.map(fresh.calendar_list, fn cal ->
          if MapSet.member?(ids, cal.id), do: %{cal | selected: false}, else: cal
        end)

      write_selection(fresh, %{calendar_list: calendar_list})
    end)
    |> invalidate_after_commit()
  end

  @doc """
  `deselect_missing/2` for CalDAV collections, by path: removes them from
  `calendar_paths` too, since pruning paths alone would leave them selected,
  failing booking pages closed.
  """
  @spec remove_missing_paths(
          Tymeslot.Integrations.Calendar.CalendarIntegrationSchema.t(),
          [String.t()]
        ) ::
          {:ok, Tymeslot.Integrations.Calendar.CalendarIntegrationSchema.t()}
          | {:error, Ecto.Changeset.t() | :not_found | term()}
  def remove_missing_paths(%{id: id}, paths) do
    gone? = fn path -> Enum.any?(paths, &UriUtils.uri_safe_match?(&1, path)) end

    id
    |> CalendarSelectionQueries.with_locked(fn fresh ->
      calendar_list =
        Enum.map(fresh.calendar_list || [], fn cal ->
          if gone?.(cal.path || cal.id), do: %{cal | selected: false}, else: cal
        end)

      write_selection(fresh, %{
        calendar_paths: Enum.reject(fresh.calendar_paths || [], gone?),
        calendar_list: calendar_list
      })
    end)
    |> invalidate_after_commit()
  end

  # The one write of a selection that can drop calendars the server stopped
  # listing: what it deselects is recorded on the row it deselects them on,
  # merged into what `fresh` (read under the row lock) already records, and
  # the email is scheduled in the same transaction. A retry finds them
  # already deselected and records and sends nothing.
  defp write_selection(fresh, attrs) do
    removed = RemovedCalendars.removed(fresh.calendar_list, attrs.calendar_list)
    recorded = RemovedCalendars.merge(fresh.removed_calendars, removed, DateTime.utc_now())

    with {:ok, updated} <- CalendarSelectionQueries.update_selection(fresh, attrs, recorded),
         :ok <- RemovedCalendars.notify(fresh, removed) do
      {:ok, updated}
    end
  end

  # Dropped once the write commits, never inside a caller's transaction,
  # where a read in between would cache the old answer again.
  defp invalidate_after_commit({:ok, %{user_id: user_id} = integration} = ok) do
    unless CalendarIntegrationLockQueries.in_transaction?() do
      UncachedCalendars.forget_unused(integration)
      Availability.changed(user_id)
    end

    ok
  end

  defp invalidate_after_commit(error), do: error

  @doc """
  Persists `calendar_list` together with the `calendar_paths` derived from
  its `selected: true` entries.

  `calendar_paths` is what the CalDAV sync worker iterates over to decide
  which collections to fetch; `calendar_list` carries per-calendar metadata
  (name, type, selected). The two MUST move together — writing one
  without the other would leave a calendar toggled off in the dashboard still
  being synced, because the worker never sees the change.

  Always use this rather than passing a bare `%{calendar_list: ...}` to
  `IntegrationWrites.update/2`.
  """
  @spec persist_calendar_list(
          Tymeslot.Integrations.Calendar.CalendarIntegrationSchema.t(),
          [CalendarEntry.t()]
        ) ::
          {:ok, Tymeslot.Integrations.Calendar.CalendarIntegrationSchema.t()} | {:error, any()}
  def persist_calendar_list(integration, calendar_list) when is_list(calendar_list) do
    IntegrationWrites.update(
      integration,
      calendar_list_attrs(calendar_list)
    )
  end

  @doc """
  Builds the `%{calendar_list: ..., calendar_paths: ...}` attribute pair
  to merge into a multi-field update (e.g. reconnection, which also
  rewrites credentials). For updates that only touch the selection, prefer
  `persist_calendar_list/2`.
  """
  @spec calendar_list_attrs([CalendarEntry.t()]) :: %{
          calendar_list: [CalendarEntry.t()],
          calendar_paths: [String.t()]
        }
  def calendar_list_attrs(calendar_list) when is_list(calendar_list) do
    %{calendar_list: calendar_list, calendar_paths: derive_selected_paths(calendar_list)}
  end

  @doc """
  Returns the paths of the calendars marked `selected: true`.

  Falls back to `id` when `path` is absent (CalDAV discovery emits only
  `id`).
  """
  @spec derive_selected_paths([CalendarEntry.t()]) :: [String.t()]
  def derive_selected_paths(calendar_list) when is_list(calendar_list) do
    for cal <- calendar_list,
        entry = cal |> CalendarEntry.normalize() |> CalendarEntry.with_defaults(),
        entry.selected,
        path = entry.path,
        is_binary(path),
        path != "",
        do: path
  end

  @doc """
  Returns the entries from a `calendar_list` whose `selected` flag is truthy,
  including read-only ones.

  Use this for conflict-checking visibility — a calendar the user cannot
  write to can still surface existing events. Returns `[]` for nil input so
  callers can treat absent and empty selections uniformly. See
  `writable_calendars/1` for the narrower booking/sync-target variant.
  """
  @spec selected_calendars([CalendarEntry.t()] | nil) :: [CalendarEntry.t()]
  def selected_calendars(nil), do: []

  def selected_calendars(calendar_list) when is_list(calendar_list) do
    Enum.filter(calendar_list, & &1.selected)
  end

  @doc """
  Whether `entry`'s busy time removes slots from the booking page: it is
  selected and the owner has not set it to show only. A deselected calendar
  never blocks, whatever its `blocks_availability` says.
  """
  @spec blocking?(CalendarEntry.t()) :: boolean()
  def blocking?(%CalendarEntry{selected: selected, blocks_availability: blocks}),
    do: selected and blocks

  @doc """
  Returns the entries from a `calendar_list` that block availability (see
  `blocking?/1`), read-only ones included. `[]` for nil input.
  """
  @spec blocking_calendars([CalendarEntry.t()] | nil) :: [CalendarEntry.t()]
  def blocking_calendars(nil), do: []

  def blocking_calendars(calendar_list) when is_list(calendar_list),
    do: calendar_list |> Enum.map(&CalendarEntry.normalize/1) |> Enum.filter(&blocking?/1)

  @doc """
  The calendars `entries` in the order they take the one cached row of a
  meeting several of them hold, when none is the booking calendar, which comes
  before them all: those that block availability first, since the cached reads
  of busy time take in only rows filed under a blocking calendar, and within
  each the account's own before those other people share with it. Equals keep
  their order.
  """
  @spec by_precedence([CalendarEntry.t()]) :: [CalendarEntry.t()]
  def by_precedence(entries),
    do: Enum.sort_by(entries, &{not &1.blocks_availability, not CalendarEntry.own?(&1)})

  @doc """
  Returns the selected entries from a `calendar_list` that are also
  writable — the calendars available as booking/sync targets. Read-only
  calendars can still be selected for conflict-checking visibility (see
  `selected_calendars/1`) but can never be written to, so they are excluded
  here.
  """
  @spec writable_calendars([CalendarEntry.t()] | nil) :: [CalendarEntry.t()]
  def writable_calendars(calendar_list) do
    calendar_list
    |> selected_calendars()
    |> Enum.reject(& &1.read_only)
  end

  @doc """
  Restricts a list of integrations to those that can take a new event.

  An integration whose calendars are all read-only is not a possible target,
  and offering it is worse than leaving it out: the pickers make it look
  selectable, and the write then fails with `{:error, :read_only}`. A
  subscribed ICS feed is the clearest case — `Ics.Provider` returns a single
  synthetic entry flagged `read_only: true` precisely so it stays out of every
  booking-target picker.

  An integration with **no** calendar list is kept, unless its provider is
  read-only. An empty list means "not discovered yet", not "nothing writable":
  a CalDAV account before its first discovery, or a provider that exposes one
  implicit calendar, both belong in the list and are written to through the
  provider's own default. A read-only provider is dropped whatever its list
  says, so the rule does not depend on every subscription carrying its
  synthetic entry.
  """
  @spec writable_integrations([BookingEligibility.integration()]) ::
          [BookingEligibility.integration()]
  def writable_integrations(integrations) when is_list(integrations) do
    Enum.filter(integrations, &writable_target?/1)
  end

  # Whether `integration` can take a new event. See `writable_integrations/1`.
  @spec writable_target?(BookingEligibility.integration()) :: boolean()
  defp writable_target?(integration) do
    BookingEligibility.bookable?(integration) and has_writable_calendar?(integration)
  end

  defp has_writable_calendar?(%{calendar_list: list}) when is_list(list) and list != [],
    do: writable_calendars(list) != []

  defp has_writable_calendar?(_integration), do: true

  @doc """
  Finds the calendar entry whose `path` is a prefix of the given
  provider-side identifier (e.g. a CalDAV event href). Falls back to `id`
  when `path` is absent — legacy CalDAV integrations persisted `path: nil`.
  """
  @spec find_calendar_by_path([CalendarEntry.t()], String.t() | nil) :: CalendarEntry.t() | nil
  def find_calendar_by_path(calendar_list, path)
      when is_list(calendar_list) and is_binary(path) do
    Enum.find(calendar_list, fn entry ->
      prefix = entry.path || entry.id
      is_binary(prefix) and String.starts_with?(path, prefix)
    end)
  end

  def find_calendar_by_path(_calendar_list, _path), do: nil

  @typedoc "See `Tymeslot.Integrations.Calendar.EventSelection.visibility_rule/0`."
  @type visibility_rule :: EventSelection.visibility_rule()

  defdelegate event_visible?(event, integration), to: EventSelection
  defdelegate visible_events(events, integrations), to: EventSelection
  defdelegate visibility_rules(integrations), to: EventSelection
  defdelegate entries_rule(entries), to: EventSelection
  defdelegate calendar_for_event(event, calendar_list), to: EventSelection
  defdelegate event_writable?(event, integration), to: EventSelection
end
