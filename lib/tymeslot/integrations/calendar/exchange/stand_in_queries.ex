defmodule Tymeslot.Integrations.Calendar.Exchange.StandInQueries do
  @moduledoc """
  The cached Exchange rows the dashboard calendar writes ahead of the sync,
  and how the sync takes them over.

  An Exchange event blocks through the `busy_only` rows of the availability
  read and shows through the `display_only` row of the item read. An event
  just created on the dashboard, moved to Exchange or given a new time is in
  neither yet, so its row is filed as `both` and blocks by itself, unless it
  is in a folder the availability read leaves out (`role/1`).

  Two things about such a row last only until the next sync:

    * **Its role.** Once an availability read has covered the event, the row
      must stop blocking, or the time it was cached at stays blocked after the
      event moves in Outlook (`settle/2`).
    * **Its uid.** EWS does not report the iCalendar UID on a create, so a new
      event's row is keyed by its item id, while the item read keys it by the
      UID. The row is re-keyed rather than joined by a second one (`adopt/2`).
  """

  import Ecto.Query, warn: false

  alias Tymeslot.Availability.BookabilityOverrideSchema
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.ColourOverride
  alias Tymeslot.Integrations.Calendar.EventRole
  alias Tymeslot.Integrations.Calendar.IntegrationCacheQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Repo

  # What the organiser chose for an event, keyed by its cached uid.
  @overrides [BookabilityOverrideSchema, ColourOverride]

  # How a row in the mailbox's main calendar is filed when not by the folder's
  # id (`Exchange.Provider.create_event/2`).
  @main_calendar_names [nil, "", "primary", "calendar"]

  @doc """
  The role of the cached row `row` the dashboard has just written for an
  Exchange event: `both`, or `display_only` in a folder other than the
  mailbox's main calendar, whose events the availability read leaves out
  (`AvailabilityView`). A mailbox whose main calendar is not known blocks.
  """
  @spec role(%{
          required(:calendar_integration_id) => pos_integer(),
          required(:provider_calendar_id) => String.t() | nil,
          optional(atom()) => term()
        }) :: String.t()
  def role(%{provider_calendar_id: name}) when name in @main_calendar_names,
    do: EventRole.both()

  def role(%{calendar_integration_id: integration_id, provider_calendar_id: folder_id}) do
    folders =
      CalendarIntegrationSchema
      |> where([i], i.id == ^integration_id)
      |> select([i], i.calendar_list)
      |> Repo.one()

    case Enum.find(folders || [], &CalendarEntry.normalize(&1).primary) do
      %{id: main_id} when main_id != folder_id -> EventRole.display_only()
      _main_or_unknown -> EventRole.both()
    end
  end

  @doc """
  Files the integration's `both` rows last written before `read_at` as
  `display_only`. `read_at` is when an availability read that has since been
  cached began: a row written later may not be in it, and blocks on.
  """
  @spec settle(pos_integer(), DateTime.t()) :: :ok
  def settle(integration_id, read_at) do
    both = EventRole.both()

    # An integration deleted meanwhile has no rows left to settle.
    _result =
      IntegrationCacheQueries.under_lock(integration_id, fn ->
        integration_id
        |> rows()
        |> where([e], e.role == ^both and e.updated_at < ^read_at)
        |> Repo.update_all(set: [role: EventRole.display_only()])
      end)

    :ok
  end

  @doc """
  Re-keys the rows cached under the item id of one of `events` to the uid the
  item read now gives that event, with the organiser's choices for it. A row
  already cached under that uid stays, and takes the other's video if it has
  none. Answers how many rows were taken over.

  An occurrence of a series is keyed by its item id for good, and its event
  says so, so its row is left alone.
  """
  @spec adopt(pos_integer(), [CalendarEvent.t()]) :: {:ok, non_neg_integer()} | {:error, term()}
  def adopt(integration_id, events) do
    uids =
      for %{uid: uid, provider_event_id: item_id} <- events, uid != item_id, into: %{} do
        {item_id, uid}
      end

    IntegrationCacheQueries.under_lock(integration_id, fn ->
      stand_ins = stand_ins(integration_id, Map.keys(uids))
      Enum.each(stand_ins, &rekey(integration_id, &1, Map.fetch!(uids, &1.uid)))
      length(stand_ins)
    end)
  end

  defp stand_ins(integration_id, item_ids) do
    integration_id
    |> rows()
    |> where([e], e.uid in ^item_ids and e.provider_event_id == e.uid)
    |> Repo.all()
  end

  defp rekey(integration_id, stand_in, uid) do
    case integration_id |> rows() |> where([e], e.uid == ^uid) |> Repo.one() do
      nil ->
        integration_id |> row(stand_in) |> Repo.update_all(set: [uid: uid])

      synced ->
        integration_id |> row(synced) |> Repo.update_all(set: handed_on(stand_in, synced))
        integration_id |> row(stand_in) |> Repo.delete_all()
    end

    Enum.each(@overrides, &rekey_override(&1, integration_id, stand_in.uid, uid))
  end

  defp handed_on(stand_in, synced) do
    owned = [created_by_tymeslot: stand_in.created_by_tymeslot or synced.created_by_tymeslot]

    if is_nil(synced.video_link) and is_nil(synced.video_integration_id),
      do:
        owned ++
          [
            video_link: stand_in.video_link,
            video_integration_id: stand_in.video_integration_id
          ],
      else: owned
  end

  # A choice already made under the new uid is the newer one.
  defp rekey_override(schema, integration_id, item_id, uid) do
    overrides = where(schema, [o], o.calendar_integration_id == ^integration_id)

    if overrides |> where([o], o.provider_uid == ^uid) |> Repo.exists?(),
      do: overrides |> where([o], o.provider_uid == ^item_id) |> Repo.delete_all(),
      else:
        overrides
        |> where([o], o.provider_uid == ^item_id)
        |> Repo.update_all(set: [provider_uid: uid])
  end

  defp rows(integration_id),
    do: where(ProviderCalendarEventSchema, [e], e.calendar_integration_id == ^integration_id)

  defp row(integration_id, %{id: id}), do: integration_id |> rows() |> where([e], e.id == ^id)
end
