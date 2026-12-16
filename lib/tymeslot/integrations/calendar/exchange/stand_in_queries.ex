defmodule Tymeslot.Integrations.Calendar.Exchange.StandInQueries do
  @moduledoc """
  The cached Exchange rows the dashboard calendar writes ahead of the sync,
  and how the sync takes them over.

  An Exchange event blocks through the `busy_only` rows of the availability
  read and shows through the `display_only` row of the item read. An event
  just created on the dashboard, moved to Exchange or given a new time is in
  neither yet, so its row is filed as `both` and blocks by itself, unless it
  is in a folder the availability read leaves out (`role/1`). The read
  answers for a mailbox's main calendar: the login's own, or that of another
  person's mailbox the login lists (`Exchange.MainCalendarQueries`).

  Two things about such a row last only until the next sync:

    * **Its role.** Once an availability read of its mailbox has covered the
      event, the row must stop blocking, or the time it was cached at stays
      blocked after the event moves in Outlook (`settle/3`).
    * **Its uid.** EWS does not report the iCalendar UID on a create, so a new
      event's row is keyed by its item id, while the item read keys it by the
      UID. The row is re-keyed rather than joined by a second one (`adopt/2`).
      Guests keep the item id as their entry's UID
      (`Tymeslot.Meetings.AttendeeNotifications.SeriesIdentity`).
  """

  import Ecto.Query, warn: false

  alias Tymeslot.AccountLimits.SendingBudget.ChargedRecipientQueries
  alias Tymeslot.Integrations.Calendar.BookabilityOverrideSchema
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.ColourOverride
  alias Tymeslot.Integrations.Calendar.EventRole
  alias Tymeslot.Integrations.Calendar.Exchange.MainCalendarQueries
  alias Tymeslot.Integrations.Calendar.IntegrationCacheQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.UndeliveredUpdateQueries
  alias Tymeslot.Repo

  # What the organiser chose for an event, keyed by its cached uid.
  @overrides [BookabilityOverrideSchema, ColourOverride]

  @doc """
  The role of the cached row `row` the dashboard has just written for an
  Exchange event: `both`, or `display_only` in a folder other than a
  mailbox's main calendar, whose events the availability read leaves out
  (`AvailabilityView`). A mailbox whose main calendar is not known blocks.
  """
  @spec role(%{
          required(:calendar_integration_id) => pos_integer(),
          required(:provider_calendar_id) => String.t() | nil,
          optional(atom()) => term()
        }) :: String.t()
  def role(%{calendar_integration_id: integration_id, provider_calendar_id: folder_id}) do
    case MainCalendarQueries.holds?(integration_id, folder_id) do
      false -> EventRole.display_only()
      _main_or_unknown -> EventRole.both()
    end
  end

  @doc """
  Files the integration's `both` rows last written before `read_at` as
  `display_only`, but for those in the calendars `unread`. `read_at` is when
  an availability read that has since been cached began: a row written later
  may not be in it, and blocks on. `unread` are the calendars of other
  people's mailboxes whose read failed or was not cached: their busy time is
  the last one cached, which a row in them may not be in either.
  """
  @spec settle(pos_integer(), DateTime.t(), [String.t()]) :: :ok
  def settle(integration_id, read_at, unread) do
    both = EventRole.both()

    # An integration deleted meanwhile has no rows left to settle.
    _result =
      IntegrationCacheQueries.under_lock(integration_id, fn ->
        integration_id
        |> rows()
        |> where([e], e.role == ^both and e.updated_at < ^read_at)
        |> where([e], e.provider_calendar_id not in ^unread)
        |> Repo.update_all(set: [role: EventRole.display_only()])
      end)

    :ok
  end

  @doc """
  Re-keys the rows cached under the item id of one of `events` to the uid the
  item read now gives that event, with the organiser's choices and the
  undelivered-update notices and the guests charged for it
  (`Tymeslot.AccountLimits.SendingBudget`). The row keeps its id, which a guest
  update waiting to be sent names it by. A row already cached under that uid
  is dropped, and its video and guests, where it has any, are kept over the
  other's. Answers how many rows were taken over.

  Call it before the write that caches `events`, which brings the re-keyed
  row up to date.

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
    synced = integration_id |> rows() |> where([e], e.uid == ^uid) |> Repo.one()
    if synced, do: integration_id |> row(synced) |> Repo.delete_all()

    integration_id
    |> row(stand_in)
    |> Repo.update_all(set: [uid: uid] ++ handed_on(synced, stand_in))

    Enum.each(@overrides, &rekey_override(&1, integration_id, stand_in.uid, uid))
    UndeliveredUpdateQueries.rekey(integration_id, stand_in.uid, uid)
    ChargedRecipientQueries.carry_over(integration_id, stand_in.uid, uid)
  end

  defp handed_on(nil, _stand_in), do: []

  defp handed_on(synced, stand_in) do
    [
      created_by_tymeslot: stand_in.created_by_tymeslot or synced.created_by_tymeslot,
      ical_sequence: max(stand_in.ical_sequence, synced.ical_sequence)
    ] ++ video(synced) ++ guests(synced)
  end

  defp video(%{video_link: nil, video_integration_id: nil}), do: []

  defp video(synced),
    do: [video_link: synced.video_link, video_integration_id: synced.video_integration_id]

  # With what those guests were last told.
  defp guests(%{attendees: attendees}) when attendees in [nil, []], do: []

  defp guests(synced),
    do: [attendees: synced.attendees, last_notified_state: synced.last_notified_state]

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
