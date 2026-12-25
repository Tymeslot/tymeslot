defmodule Tymeslot.Integrations.Calendar.FormerUidQueries do
  @moduledoc """
  Hands a cached row, and all that is kept by its uid, over to the uid its event
  now has.

  An event names the uids its row may still be cached under
  (`CalendarEvent.former_uids`): those of some dates of a series in a time zone
  only its calendar knows, which were once told apart by another clock
  (`ICalNormaliser.OwnClock`). Without this such a date would come back as a new
  event, without its colour, its busy or free choice, its video and what its
  guests hold.

  A video room recorded for the event under its former uid finds it again by the
  link its row keeps (`Tymeslot.CalendarGrid.EventVideoRooms.hand_to_link_holder/1`).
  """

  import Ecto.Query

  alias Tymeslot.AccountLimits.SendingBudget.ChargedRecipientQueries
  alias Tymeslot.Integrations.Calendar.BookabilityOverrideSchema
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.ColourOverride
  alias Tymeslot.Integrations.Calendar.IntegrationCacheQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.UndeliveredUpdateQueries
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntryQueries
  alias Tymeslot.Repo

  # What the organiser chose for an event, keyed by its cached uid.
  @choices [BookabilityOverrideSchema, ColourOverride]

  # Kept well under PostgreSQL's 65,535 bind-parameter limit.
  @chunk_size 1000

  @typedoc "A former uid, and the uid and `RECURRENCE-ID` its event has now."
  @type claim :: {String.t(), %{uid: String.t(), recurrence_id: String.t() | nil}}

  @doc """
  The former uids of `events`, a whole read, with the event each belongs to. One
  that is another event's uid now is left out.
  """
  @spec claims([CalendarEvent.t()]) :: [claim()]
  def claims(events) do
    case Enum.reject(events, &(&1.former_uids == [])) do
      [] ->
        []

      renamed ->
        current = MapSet.new(events, & &1.uid)

        claims =
          for event <- renamed,
              uid <- event.former_uids,
              uid not in current,
              do: {uid, Map.take(event, [:uid, :recurrence_id])}

        # The changed dates first: nothing else knows the row of a change.
        Enum.sort_by(claims, fn {_uid, event} -> is_nil(event.recurrence_id) end)
    end
  end

  @doc """
  Re-keys the integration's rows cached under a former uid among `claims` to the
  uid their event has now. The row keeps its id, which a guest update waiting to
  be sent names it by.

  A changed date takes over only the row of that same change, and then in place
  of the row its original date is cached under. Any other takes over a row only
  while it has none of its own.

  Call it before the write that caches the events, which brings the rows up to
  date and deletes what is left under a former uid.
  """
  @spec take_over(pos_integer(), [claim()]) :: :ok | {:error, term()}
  def take_over(_integration_id, []), do: :ok

  def take_over(integration_id, claims) do
    with {:ok, _rows} <-
           IntegrationCacheQueries.under_lock(integration_id, fn ->
             rows = rows(integration_id, claims)
             Enum.reduce(claims, rows, &take_over(&1, &2, integration_id))
           end),
         do: :ok
  end

  # What each uid involved is cached as, by uid.
  defp rows(integration_id, claims) do
    claims
    |> Enum.flat_map(fn {former_uid, event} -> [former_uid, event.uid] end)
    |> Enum.uniq()
    |> Enum.chunk_every(@chunk_size)
    |> Enum.flat_map(fn uids ->
      ProviderCalendarEventSchema
      |> where([e], e.calendar_integration_id == ^integration_id and e.uid in ^uids)
      |> select([e], {
        e.uid,
        %{id: e.id, recurrence_id: fragment("?->>'recurrence_id'", e.provider_metadata)}
      })
      |> Repo.all()
    end)
    |> Map.new()
  end

  defp take_over({former_uid, event}, rows, integration_id) do
    if heir?(event, rows[former_uid], rows[event.uid]) do
      rekey(integration_id, rows[former_uid], rows[event.uid], former_uid, event.uid)
      {row, rows} = Map.pop!(rows, former_uid)
      Map.put(rows, event.uid, row)
    else
      rows
    end
  end

  defp heir?(_event, nil, _own), do: false
  defp heir?(%{recurrence_id: nil}, former, own), do: is_nil(former.recurrence_id) and is_nil(own)
  defp heir?(%{recurrence_id: changed}, former, _own), do: former.recurrence_id == changed

  defp rekey(integration_id, row, replaced, from_uid, to_uid) do
    if replaced, do: Repo.delete_all(by_id(replaced))
    Repo.update_all(by_id(row), set: [uid: to_uid])

    Enum.each(@choices, &rekey_choice(&1, integration_id, from_uid, to_uid))
    UndeliveredUpdateQueries.rekey(integration_id, from_uid, to_uid)
    ChargedRecipientQueries.carry_over(integration_id, from_uid, to_uid)
    SeriesEntryQueries.refile(integration_id, from_uid, to_uid)
  end

  defp by_id(%{id: id}), do: where(ProviderCalendarEventSchema, [e], e.id == ^id)

  # A choice made for the row taken over counts for more than one made for the
  # row it replaces.
  defp rekey_choice(schema, integration_id, from_uid, to_uid) do
    choices = where(schema, [c], c.calendar_integration_id == ^integration_id)
    made = where(choices, [c], c.provider_uid == ^from_uid)

    if Repo.exists?(made) do
      choices |> where([c], c.provider_uid == ^to_uid) |> Repo.delete_all()
      Repo.update_all(made, set: [provider_uid: to_uid])
    end
  end
end
