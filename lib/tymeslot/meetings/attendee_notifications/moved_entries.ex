defmodule Tymeslot.Meetings.AttendeeNotifications.MovedEntries do
  @moduledoc """
  Carries the entries the guests of an event hold across a move to another
  calendar, which files the event, or the whole series, under a new UID.

  The guests' calendars match an email to an entry by its UID, so an email
  sent under the new one would add a second entry and leave the first where
  it was. The record (`Tymeslot.Meetings.AttendeeNotifications.SeriesEntries`)
  keeps the UID and the SEQUENCE they hold, and is moved to where the event
  is filed now. It is kept apart from the cached row, which a sync may delete
  and rebuild.

  `held/2` reads the entries while the original's rows are still cached, and
  `carry_event/2` or `carry_series/3` moves them once the original is gone.
  An edit of a whole series, or of one occurrence and every following one,
  files occurrences under new UIDs without leaving the calendar; there
  `rewritten/4` reads what `refile/1` then writes, each entry with the timing
  the write gave its occurrence, whether or not the guests are told of it.
  The caller carries nothing for an original left behind on its calendar,
  which still has its guests' entry, and `held/2` finds none for an event
  someone else organises, whose guests Tymeslot never emails. Outlook does
  email the guests itself about the original's end and the copy, but that is
  about an entry of its own: the attachments Tymeslot sends have their UIDs
  under Tymeslot's domain (`Tymeslot.Meetings.CalendarText.IcsGenerator`).
  """

  alias Tymeslot.Integrations.Calendar.Recurrence.Occurrence
  alias Tymeslot.Meetings.AttendeeNotifications.Recipients
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntries
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesGuests
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesIdentity

  @typedoc "The event the entries were read for, as it was cached, and the entries."
  @opaque t :: %{event: map(), entries: [SeriesIdentity.entry()]}

  @typedoc """
  The entries a write to a whole series files elsewhere, each with its address
  there, and where it leaves the entry of the event it was made from.
  """
  @opaque rewrite :: %{
            event: map(),
            moves: [{Occurrence.series_address(), SeriesIdentity.entry()}],
            edited: SeriesEntries.guest_entry() | nil
          }

  @typedoc """
  Where a write leaves the entry filed under a UID: the series' address, the UID
  it has there, and whether the write moved its occurrence with the edited one.
  """
  @type refiled :: {Occurrence.series_address(), String.t(), :moved | :kept}

  @typedoc "The event on its new calendar, as its cached row there identifies it."
  @type moved_event :: %{
          required(:calendar_integration_id) => pos_integer(),
          required(:provider) => String.t(),
          required(:uid) => String.t(),
          required(:provider_event_id) => String.t() | nil,
          optional(atom()) => term()
        }

  @doc """
  The entries the guests of `event`, or of the series it belongs to, hold,
  for a move the user `user_id` makes.
  """
  @spec held(map(), pos_integer()) :: t()
  def held(event, user_id) do
    row = Occurrence.cached_row(event)
    entries = if carried?(row, user_id), do: SeriesIdentity.held_entries(row), else: []

    %{event: row, entries: Enum.map(entries, &Map.put(&1, :sequence, &1.sent_sequence))}
  end

  defp carried?(row, user_id) do
    Recipients.organised_by?(row, user_id) and
      (row.attendees not in [nil, []] or SeriesEntries.recorded(row) != [])
  end

  @doc """
  The entries a write to the whole series of `row`, made by the user `user_id`,
  files elsewhere or moves. `row` is the cached row as it was before the write,
  `updated` as the write left it. `refile` answers, for the UID an entry is filed
  under, where the write leaves it. An entry known from the cached rows alone,
  which the write is about to delete, is recorded even where it stays. `row`'s
  own entry is among those moved, held by nobody when no email about it went
  out on its own.
  """
  @spec rewritten(map(), map(), pos_integer(), (String.t() -> refiled())) :: rewrite()
  def rewritten(row, updated, user_id, refile) do
    with true <- Recipients.organised_by?(row, user_id),
         {:ok, address} <- Occurrence.series_address(row) do
      recorded = SeriesEntries.recorded(row)

      %{
        event: row,
        moves:
          if(carried?(row, user_id),
            do: moves({row, updated}, recorded, address, refile),
            else: []
          ),
        edited: edited(row, recorded, refile)
      }
    else
      _not_told_of -> %{event: row, moves: [], edited: nil}
    end
  end

  defp moves({row, updated}, recorded, address, refile) do
    known = MapSet.new(recorded, & &1.uid)

    for entry <- with_own(SeriesIdentity.held_entries(row), row),
        {to, filed_uid, move} = refile.(entry.filed_uid),
        {to, filed_uid} != {address, entry.filed_uid} or entry.uid in known or
          entry.held_by != [] do
      entry = if move == :moved, do: SeriesIdentity.moved(entry, row, updated), else: entry
      {to, Map.merge(entry, %{filed_uid: filed_uid, sequence: entry.sent_sequence})}
    end
  end

  defp edited(row, recorded, refile) do
    {to, filed_uid, _move} = refile.(SeriesIdentity.filed_uid(row))

    %{
      address: SeriesEntries.address_key(to),
      uid: SeriesIdentity.held_uid(row, recorded),
      filed_uid: filed_uid,
      other_guests: other_guests(row, recorded, &(elem(refile.(&1), 0) == to))
    }
  end

  # Those on a date the write leaves in the edited one's series. `in_series?`
  # says so of the uid a date is filed under.
  defp other_guests(row, recorded, in_series?) do
    holders = recorded |> Enum.flat_map(&List.wrap(&1.held_by)) |> MapSet.new()

    row
    |> SeriesGuests.on_other_dates(&in_series?.(SeriesIdentity.filed_uid(&1)))
    |> Enum.filter(&(&1 in holders))
  end

  @doc """
  The entry of the event a write to its series was made from, as `rewritten/4`
  read it, for the event the write answers (`:guest_entry`): the UID the guests
  hold, and where it is filed once `refile/1` ran. The event's own uid finds
  neither: no occurrence has it any more, or another one does.
  """
  @spec edited(rewrite()) :: SeriesEntries.guest_entry() | nil
  def edited(%{edited: edited}), do: edited

  defp with_own(entries, row) do
    case SeriesIdentity.own_entry(row, SeriesEntries.recorded(row)) do
      [%{uid: uid} = own] ->
        case Enum.split_with(entries, &(&1.uid == uid)) do
          {[], _others} -> [Map.put(own, :held_by, []) | entries]
          {[held], others} -> [Map.merge(held, Map.take(own, [:start, :end])) | others]
        end

      [] ->
        entries
    end
  end

  @doc "Files the entries `rewritten/4` read where the write to their series left them."
  @spec refile(rewrite()) :: :ok
  def refile(%{event: event, moves: moves}), do: SeriesEntries.refile(event, moves)

  @doc "Files the entry `held` read for a single event under `moved`."
  @spec carry_event(t(), moved_event()) :: :ok
  def carry_event(%{entries: []}, _moved), do: :ok

  def carry_event(%{event: event, entries: entries}, moved) do
    filed_uid = SeriesIdentity.filed_uid(moved)
    SeriesEntries.move(event, moved, Enum.map(entries, &Map.put(&1, :filed_uid, filed_uid)))
  end

  @doc """
  Files the entries `held` read for a series under the series `written` to
  the integration `integration_id`: its iCalendar UID, `:uid`, and its
  master's id or its resource's href, `:id`. An occurrence is filed under its
  series' UID and a stamp of its slot (`SeriesIdentity.filed_uid/1`), which a
  copy of the series keeps.
  """
  @spec carry_series(t(), pos_integer(), %{
          required(:uid) => String.t(),
          required(:id) => String.t(),
          optional(atom()) => term()
        }) :: :ok
  def carry_series(%{entries: []}, _integration_id, _written), do: :ok

  def carry_series(%{event: event, entries: entries}, integration_id, written) do
    {:ok, {kind, id}} = Occurrence.series_address(event)

    # A move within one Google account keeps the series' id and UID.
    if {event.calendar_integration_id, id} == {integration_id, written.id} do
      :ok
    else
      series_uid = series_uid(event)

      SeriesEntries.move(
        event,
        {integration_id, {kind, written.id}},
        Enum.map(entries, &rename(&1, series_uid, written.uid))
      )
    end
  end

  # A row that names no series apart from itself is the series' own.
  defp series_uid(%{recurring_event_id: master_id} = event) do
    SeriesIdentity.series_uid(event) || if(master_id in [nil, ""], do: event.uid)
  end

  defp rename(entry, nil, _new_uid), do: entry

  defp rename(%{filed_uid: filed} = entry, series_uid, new_uid) do
    if filed == series_uid or String.starts_with?(filed, series_uid <> "_"),
      do: %{entry | filed_uid: String.replace_prefix(filed, series_uid, new_uid)},
      else: entry
  end
end
