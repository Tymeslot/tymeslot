defmodule Tymeslot.Integrations.Calendar.CalendarEntry do
  @moduledoc """
  Custom `Ecto.Type` for a single entry in `CalendarIntegrationSchema.calendar_list`.

  Calendar payloads reach the app in two shapes: string-keyed once they have
  round-tripped through the `calendar_list` JSONB column, atom-keyed straight
  from provider discovery (Google, Outlook, CalDAV/XML). Rather than every
  context, worker, and view defending for both key types at every read, this
  type normalises the shape once, at the schema boundary — `cast/1` accepts
  either shape (and a raw discovery map's `href` as a synonym for `path`),
  `load/1` casts what Postgres returns, `dump/1` writes canonical string keys
  back. Everything downstream reads a plain struct field.

  `normalize/1` is the same normalisation exposed for callers that need to
  reconcile a calendar map (e.g. fresh discovery output) before persistence
  has had a chance to run it through `cast/1` — mirrors the reference pattern
  in `Tymeslot.Integrations.Calendar.CalDAV.QueueWiring.normalize_event_data/1`.

  ## Fields

    * `:id` — provider identifier
    * `:path` — CalDAV collection path; falls back to the discovery `href`
      key, since CalDAV XML discovery emits only `href`. Absent for
      Google/Outlook, which identify calendars by `:id` alone.
    * `:name` — display name
    * `:type` — CalDAV resource type, defaults to `"calendar"`
    * `:selected` — whether the user has enabled this calendar for conflict
      checking/sync, defaults to `false`
    * `:read_only` — whether the provider reports this calendar as
      unwritable, defaults to `false`
    * `:primary` — whether the provider marks this as the account's default
      calendar, defaults to `false`
    * `:blocks_availability` — whether the calendar's busy time removes
      slots from the booking page, defaults to `true`. Effective only while
      `:selected` (see `Tymeslot.Integrations.Calendar.Selection.blocking?/1`),
      and kept while deselected so re-ticking the calendar restores it. A
      missing key reads as `true`: every calendar blocked before the choice
      existed, so a legacy row keeps blocking.
    * `:free_busy_only` — the calendar is shared with the account as busy
      times only (Google's `freeBusyReader`): Tymeslot can block on it but
      has no events to show, defaults to `false`
    * `:owner_name` — display name of the person whose calendar this is,
      set only when it is not the integration account's own calendar (a
      calendar shared with or delegated to the account). Defaults to `nil`.
    * `:owner_address` — that person's email address, under the same rule.
      Defaults to `nil`. A provider that books or reads busy times on the
      owner's behalf uses it as the owner's mailbox.
    * `:owner_principal` — for a calendar delegated to a CalDAV account, the
      href of the principal that delegated it, so a rediscovery can tell
      whose calendar it is when that principal does not answer. Defaults to
      `nil`, and is `nil` for every other calendar.
    * `:color` — provider display colour (Google `backgroundColor`, Outlook
      `color`, CalDAV `calendar-color`), when supplied
    * `:raw` — internal passthrough for keys `cast/1` doesn't recognise
      (e.g. Google's `description`/`access_role`, discovery's
      `metadata`/`provider`), so a
      round-trip through this type never silently drops data it doesn't
      understand. Not part of the public reading surface: callers must not
      read or rely on this field, only the thirteen named ones above.

  Every provider follows one rule for the owner fields: both `nil` means
  "the account's own calendar", so they are never filled for the account's
  own calendars. They are named `:owner_name`/`:owner_address` rather than
  `:owner` because an Outlook calendar list not rediscovered since these
  fields existed holds an `owner` key in `:raw` (the owner's name, for every
  calendar including the account's own), and that legacy key is not read as
  either field. `owner_label/1` gives the text to
  show next to a shared calendar's name.

  `:primary` and `:color` were added after `:id`/`:path`/`:name`/`:type`/
  `:selected`/`:read_only`. No writer rewrote already-persisted
  `calendar_list` rows when these fields were introduced, so any integration
  connected before this change loads with `primary: false` and `color: nil`
  regardless of the provider's actual data, until its calendar list is next
  rediscovered (e.g. via a manual refresh). Callers that rely on `:primary`
  or `:color` must treat `false`/`nil` as "unknown", not as a confirmed
  negative, for calendars that predate this field.
  """

  use Ecto.Type

  @known_keys ~w(id path href name type selected read_only primary color blocks_availability free_busy_only owner_name owner_address owner_principal)

  @type t :: %__MODULE__{
          id: String.t() | nil,
          path: String.t() | nil,
          name: String.t() | nil,
          type: String.t() | nil,
          selected: boolean(),
          read_only: boolean(),
          primary: boolean(),
          blocks_availability: boolean(),
          free_busy_only: boolean(),
          color: String.t() | nil,
          owner_name: String.t() | nil,
          owner_address: String.t() | nil,
          owner_principal: String.t() | nil,
          raw: map()
        }

  defstruct id: nil,
            path: nil,
            name: nil,
            type: "calendar",
            selected: false,
            read_only: false,
            primary: false,
            blocks_availability: true,
            free_busy_only: false,
            color: nil,
            owner_name: nil,
            owner_address: nil,
            owner_principal: nil,
            raw: %{}

  @impl Ecto.Type
  def type, do: :map

  @impl Ecto.Type
  def cast(%__MODULE__{} = entry), do: {:ok, entry}
  def cast(%_struct{}), do: :error

  def cast(map) when is_map(map) do
    {:ok,
     %__MODULE__{
       id: fetch(map, :id),
       path: fetch(map, :path) || fetch(map, :href),
       name: fetch(map, :name),
       type: fetch(map, :type) || "calendar",
       selected: fetch(map, :selected) || false,
       read_only: fetch(map, :read_only) || false,
       primary: fetch(map, :primary) || false,
       blocks_availability: fetch(map, :blocks_availability) != false,
       free_busy_only: fetch(map, :free_busy_only) || false,
       color: fetch(map, :color),
       owner_name: fetch(map, :owner_name),
       owner_address: fetch(map, :owner_address),
       owner_principal: fetch(map, :owner_principal),
       raw: extract_raw(map)
     }}
  end

  def cast(_other), do: :error

  @impl Ecto.Type
  def load(map) when is_map(map), do: cast(map)
  def load(_other), do: :error

  @impl Ecto.Type
  def dump(%__MODULE__{} = entry) do
    {:ok,
     Map.merge(entry.raw, %{
       "id" => entry.id,
       "path" => entry.path,
       "name" => entry.name,
       "type" => entry.type,
       "selected" => entry.selected,
       "read_only" => entry.read_only,
       "primary" => entry.primary,
       "blocks_availability" => entry.blocks_availability,
       "free_busy_only" => entry.free_busy_only,
       "color" => entry.color,
       "owner_name" => entry.owner_name,
       "owner_address" => entry.owner_address,
       "owner_principal" => entry.owner_principal
     })}
  end

  def dump(map) when is_map(map) do
    case cast(map) do
      {:ok, entry} -> dump(entry)
      :error -> :error
    end
  end

  def dump(_other), do: :error

  @doc """
  Normalises a raw calendar map (fresh from provider discovery, atom-keyed)
  or a persisted entry (already a `#{inspect(__MODULE__)}`) into the struct.

  Gives callers outside the Ecto cast/load path the same normalised shape
  `cast/1` produces at the schema boundary (see the moduledoc).
  """
  @spec normalize(t() | map()) :: t()
  def normalize(%__MODULE__{} = entry), do: entry

  def normalize(%_struct{} = other) do
    raise ArgumentError,
          "#{inspect(__MODULE__)}.normalize/1 expects a #{inspect(__MODULE__)} or a plain map, " <>
            "got: #{inspect(other)}"
  end

  def normalize(map) when is_map(map) do
    {:ok, entry} = cast(map)
    entry
  end

  @doc """
  The text that says whose calendar this is: the owner's name when present
  and not blank, else the owner's address, else `nil` (the account's own
  calendar).
  """
  @spec owner_label(t() | map()) :: String.t() | nil
  def owner_label(calendar) do
    %__MODULE__{owner_name: name, owner_address: address} = normalize(calendar)
    present(name) || present(address)
  end

  @doc """
  Whether this is the account's own calendar rather than one another person
  shared or delegated to it: it names no owner (`owner_label/1`).
  """
  @spec own?(t() | map()) :: boolean()
  def own?(calendar), do: owner_label(calendar) == nil

  @doc """
  Fills the fallbacks callers repeatedly re-derive by hand: `path` falls
  back to `id` (CalDAV discovery emits only `id`), `id` falls back to the
  resulting `path`, and a missing `name` becomes `"Calendar"`. Idempotent —
  safe to call on an entry that already has these fields set.
  """
  @spec with_defaults(t()) :: t()
  def with_defaults(%__MODULE__{} = entry) do
    path = entry.path || entry.id
    %{entry | path: path, id: entry.id || path, name: entry.name || "Calendar"}
  end

  defp present(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp present(_value), do: nil

  defp fetch(map, key) when is_atom(key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  # Collects whatever `cast/1` didn't recognise, keyed by string so it merges
  # cleanly under the canonical string keys `dump/1` writes.
  defp extract_raw(map) do
    for {key, value} <- map,
        key_string = key_string(key),
        not is_nil(key_string) and key_string not in @known_keys,
        into: %{} do
      {key_string, value}
    end
  end

  defp key_string(key) when is_atom(key), do: Atom.to_string(key)
  defp key_string(key) when is_binary(key), do: key
  defp key_string(_key), do: nil
end
