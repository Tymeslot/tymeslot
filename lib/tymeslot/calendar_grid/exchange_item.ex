defmodule Tymeslot.CalendarGrid.ExchangeItem do
  @moduledoc """
  What a calendar-grid write has to do differently for an Exchange event.

  The Exchange sync does not read an item's notes, so a cached event's empty
  description says nothing about them. A write built from the cached event
  would therefore empty them, and deleting the original after a move would
  lose them for good. So an edit writes only the fields it changes, and a
  write that replaces or copies the notes reads them from the server first.

  The time it blocks comes from a read of the whole mailbox, cached apart from
  the event (`Exchange.SyncCycle`), so a write cannot free the event's old
  time in the cache, and asks for a sync to do it.

  Every function here leaves an event of any other provider as it is.
  """

  alias Tymeslot.CalendarGrid.SeriesEdit
  alias Tymeslot.Integrations.Calendar.Events, as: CalendarEvents
  alias Tymeslot.Integrations.Calendar.Exchange.StandInQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.Recurrence.Occurrence

  # The cache fields an edit may change that EWS is written, and what each is
  # called in `:changed_fields`. The bounds are always written together.
  @written_fields %{
    summary: :summary,
    description: :description,
    location: :location,
    transparency: :transparency,
    reminders: :reminders,
    all_day: :timing,
    start_at: :timing,
    end_at: :timing,
    start_date: :timing,
    end_date: :timing
  }

  @doc """
  Names the fields `changes` changes in an Exchange event's `payload`, as
  `:changed_fields` (`Exchange.Writes.changes_from_event_data/1`).
  """
  @spec put_changed_fields(map(), map(), map()) :: map()
  def put_changed_fields(payload, event, changes) do
    if exchange?(event) do
      fields = @written_fields |> Map.take(Map.keys(changes)) |> Map.values() |> Enum.uniq()
      Map.put(payload, :changed_fields, fields)
    else
      payload
    end
  end

  @doc """
  Refuses, with `:notes_not_synced`, a change of description that would
  replace notes the organiser was not shown: `stored` has no description and
  the item on the server has one. Notes that cannot be read are not replaced
  either. `notes_read: true` in `opts` says the new description was built
  from the server's.
  """
  @spec ensure_notes_kept(pos_integer(), map(), map(), keyword()) :: :ok | {:error, term()}
  def ensure_notes_kept(user_id, stored, %{description: _description}, opts) do
    if exchange?(stored) and stored.description in [nil, ""] and
         not Keyword.get(opts, :notes_read, false),
       do: ensure_no_notes(user_id, stored),
       else: :ok
  end

  def ensure_notes_kept(_user_id, _stored, _changes, _opts), do: :ok

  defp ensure_no_notes(user_id, stored) do
    case fetch_notes(user_id, stored) do
      {:ok, nil} -> :ok
      {:ok, _notes} -> {:error, :notes_not_synced}
      {:error, _reason} = error -> error
    end
  end

  @doc "`event` with the notes its item has on the server as its description."
  @spec with_notes(pos_integer(), map()) :: {:ok, map()} | {:error, term()}
  def with_notes(user_id, event) do
    if exchange?(event) do
      with {:ok, notes} <- fetch_notes(user_id, event), do: {:ok, %{event | description: notes}}
    else
      {:ok, event}
    end
  end

  @doc """
  The description last written to an Exchange event from the grid, which
  holds notes the caller's copy of the event lacks. `nil` when none was.
  """
  @spec written_description(map()) :: String.t() | nil
  def written_description(event) do
    with true <- exchange?(event),
         {:ok, row} <-
           ProviderCalendarEventQueries.get_by_uid(event.calendar_integration_id, event.uid) do
      row.description
    else
      _other_provider_or_uncached -> nil
    end
  end

  @doc "The attributes of a new cached row, with the role an Exchange one blocks under."
  @spec put_role(map()) :: map()
  def put_role(row),
    do: if(exchange?(row), do: Map.put(row, :role, StandInQueries.role(row)), else: row)

  @doc """
  Asks for a sync after a write that took `event` off a time it blocked: a
  delete, a move to another calendar, or an edit that wrote `fields`
  (`put_changed_fields/3`). Call it before the event's cached row is deleted.

  An event no sync has read yet (its row has no change key) blocks nothing
  but through its own row, so there is nothing to free.
  """
  @spec free_old_time(map(), [atom()]) :: :ok
  def free_old_time(event, fields \\ [:timing]) do
    if exchange?(event) and Enum.any?(fields, &(&1 in [:timing, :transparency])) and
         is_binary(Map.get(Occurrence.cached_row(event), :etag)),
       do: SeriesEdit.request_sync_unless_backing_off("exchange", event.calendar_integration_id),
       else: :ok
  end

  defp fetch_notes(user_id, event) do
    CalendarEvents.fetch_exchange_notes(
      event.provider_event_id || event.uid,
      {event.calendar_integration_id, user_id}
    )
  end

  defp exchange?(event), do: ProviderConfig.ews?(Map.get(event, :provider))
end
