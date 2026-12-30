defmodule Tymeslot.Integrations.Calendar.FormerUidQueries do
  @moduledoc """
  Hands a cached row, and all that is kept by its uid, over to the uid its event
  now has.

  An event names the uids its row may still be cached under
  (`CalendarEvent.former_uids`): those of some dates of a series in a time zone
  only its calendar knows, which were once told apart by another clock
  (`ICalNormaliser.OwnClock`), or of one that starts at a time the clocks skip,
  and that of a changed date by its `RECURRENCE-ID`
  as written, where that is not the form of its series
  (`ICalNormaliser.Expansion.slot_key/3`), and that of an event of a subscribed
  feed whose published UID others share, or shared (`Ics.Feed.parse/2`). Without
  this such an event would come back as a new one, without its colour, its busy or
  free choice, its video and what its guests hold. The former uids of an Outlook
  event are the ones its id is cached under (`Outlook.CachedUids`).

  A video room recorded for the event under its former uid finds it again by the
  link its row keeps (`Tymeslot.CalendarGrid.EventVideoRooms.hand_to_link_holder/1`).
  """

  import Ecto.Query

  alias Tymeslot.AccountLimits.SendingBudget.ChargedRecipientQueries
  alias Tymeslot.AccountLimits.SendingBudget.ChargedRecipientSchema
  alias Tymeslot.Integrations.Calendar.BookabilityOverrideSchema
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.ColourOverride
  alias Tymeslot.Integrations.Calendar.EventJobQueries
  alias Tymeslot.Integrations.Calendar.IntegrationCacheQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.UndeliveredUpdateQueries
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntryQueries
  alias Tymeslot.Repo

  # What the organiser chose for an event, keyed by its cached uid.
  @choices [BookabilityOverrideSchema, ColourOverride]

  # What a row alone holds, which no sync could give it again.
  @kept_on_row [:video_link, :video_integration_id, :last_notified_state, :ical_sequence]

  # How many uids a query names before it reads all the integration's rows.
  @most_named 1000

  @typedoc """
  A former uid, and the uid and `RECURRENCE-ID` its event has now, with what the
  row must hold to be the event's.
  """
  @type claim ::
          {String.t(),
           %{uid: String.t(), recurrence_id: String.t() | nil, held: CalendarEvent.held()}}

  @doc """
  The former uids of `events`, a whole read, with the event each belongs to, in
  the order they are to be taken over in. One that is another event's uid now is
  left out, unless what the row holds tells whose it is.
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
              {uid, held} <- event.former_uids,
              held || uid not in current,
              do: {uid, event |> Map.take([:uid, :recurrence_id]) |> Map.put(:held, held)}

        in_order(claims)
    end
  end

  # The changed dates first: nothing else knows the row of a change. The rows of
  # a series read an hour off all move the same way, and the one that has moved
  # furthest goes first, so that none finds its new uid still in use.
  defp in_order(claims) do
    {dates, changed} =
      Enum.split_with(claims, fn {_uid, event} -> is_nil(event.recurrence_id) end)

    {back, on} = Enum.split_with(dates, fn {uid, event} -> uid > event.uid end)
    new_uid = fn {_uid, event} -> event.uid end

    changed ++ Enum.sort_by(back, new_uid) ++ Enum.sort_by(on, new_uid, :desc)
  end

  @doc """
  Re-keys the integration's rows cached under a former uid among `claims` to the
  uid their event has now. The row keeps its id, which a guest update waiting to
  be sent names it by.

  A changed date takes over only the row of that same change, and then in place
  of the row its original date is cached under. Any other takes over a row only
  while it has none of its own, and only one that holds what its claim says.

  Call it before the write that caches the events, which brings the rows up to
  date and deletes what is left under a former uid.
  """
  @spec take_over(pos_integer(), [claim()]) :: :ok | {:error, term()}
  def take_over(_integration_id, []), do: :ok

  def take_over(integration_id, claims) do
    with {:ok, _moved} <-
           IntegrationCacheQueries.under_lock(integration_id, fn ->
             rows = rows(integration_id, claims)
             {_rows, moves} = Enum.reduce(claims, {rows, []}, &hand_over/2)
             rekey(integration_id, Enum.reverse(moves))
           end),
         do: :ok
  end

  @doc """
  Leaves the event of each of `claims` one row: takes over the row under its
  former uid (`take_over/2`), or, when it has a row of its own as well, adds to
  that one what only the former one has and deletes the former one.

  For a claim known to be right by the provider's id for the event, as nothing
  else says that the former row is the event's. The row under the uid the event
  has now may be another copy of the same meeting, with another id: claim it only
  for the event that is to take that row. What was kept for that event then
  counts for more than what was kept for the copy it displaces.
  """
  @spec unite(pos_integer(), [claim()]) :: :ok | {:error, term()}
  def unite(_integration_id, []), do: :ok

  def unite(integration_id, claims) do
    with {:ok, _merged} <-
           IntegrationCacheQueries.under_lock(integration_id, fn ->
             :ok = take_over(integration_id, claims)
             merge(integration_id, twice_cached(integration_id, claims))
           end),
         do: :ok
  end

  @doc """
  Forgets the colour and the busy or free choice kept under `uids`, the rows of
  which are about to stand for another copy of the same meeting than the one
  the choices were made for.
  """
  @spec forget_choices(pos_integer(), [String.t()]) :: :ok
  def forget_choices(_integration_id, []), do: :ok

  def forget_choices(integration_id, uids) do
    Enum.each(@choices, fn schema ->
      schema
      |> where([c], c.calendar_integration_id == ^integration_id and c.provider_uid in ^uids)
      |> Repo.delete_all()
    end)
  end

  @doc "The uids beginning with `prefix` that rows of the integration are cached under."
  @spec cached_from(pos_integer(), String.t()) :: MapSet.t(String.t())
  def cached_from(integration_id, prefix) do
    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id == ^integration_id)
    |> where([e], fragment("starts_with(?, ?)", e.uid, ^prefix))
    |> select([e], e.uid)
    |> Repo.all()
    |> MapSet.new()
  end

  # What each uid involved is cached as, by uid. Many of them are looked up among
  # all the integration's rows, read at once: in one query for each batch, a
  # calendar of a hundred thousand dates would hold its lock for half a minute.
  defp rows(integration_id, claims) do
    uids =
      claims
      |> Enum.flat_map(fn {former_uid, event} -> [former_uid, event.uid] end)
      |> Enum.uniq()

    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id == ^integration_id)
    |> where_uid_in(uids)
    |> select([e], {
      e.uid,
      %{
        id: e.id,
        recurrence_id: fragment("?->>'recurrence_id'", e.provider_metadata),
        start: e.start_at,
        start_date: e.start_date,
        series_start: fragment("?->>'start_time'", e.provider_metadata)
      }
    })
    |> Repo.all()
    |> Map.new()
  end

  defp where_uid_in(query, uids) when length(uids) > @most_named, do: query
  defp where_uid_in(query, uids), do: where(query, [e], e.uid in ^uids)

  defp hand_over({former_uid, event}, {rows, moves}) do
    if heir?(event, rows[former_uid], rows[event.uid]) do
      {row, rows} = Map.pop!(rows, former_uid)
      move = %{id: row.id, from: former_uid, to: event.uid, replaced: rows[event.uid]}
      {Map.put(rows, event.uid, row), [move | moves]}
    else
      {rows, moves}
    end
  end

  defp heir?(_event, nil, _own), do: false

  defp heir?(%{recurrence_id: nil, held: held}, former, own),
    do: is_nil(former.recurrence_id) and is_nil(own) and holds?(former, held)

  defp heir?(%{recurrence_id: changed}, former, _own), do: former.recurrence_id == changed

  defp holds?(_row, nil), do: true
  defp holds?(row, {:start, %Date{} = start}), do: row.start_date == start
  defp holds?(%{start: nil}, _held), do: false
  defp holds?(row, {:start, start}), do: DateTime.compare(row.start, start) == :eq
  defp holds?(row, {:series_start, start}), do: row.series_start == DateTime.to_iso8601(start)

  defp rekey(_integration_id, []), do: :ok

  # The rows are re-keyed all at once, and what is kept by uid only where there
  # is any: a series of many dates has little on them, and a query for each
  # would outlast the transaction.
  defp rekey(integration_id, moves) do
    rekey_rows(moves)
    kept = kept(integration_id)

    for %{from: from_uid, to: to_uid} <- moves,
        kept?(kept, from_uid),
        do: rekey_kept(integration_id, from_uid, to_uid, :former)

    :ok
  end

  # Each row whose event has others under former uids, with those.
  defp twice_cached(integration_id, claims) do
    uids = Enum.flat_map(claims, fn {former_uid, event} -> [former_uid, event.uid] end)

    rows =
      ProviderCalendarEventSchema
      |> where([e], e.calendar_integration_id == ^integration_id)
      |> where_uid_in(uids)
      |> select([e], struct(e, [:id, :uid, :provider_event_id | @kept_on_row]))
      |> Repo.all()
      |> Map.new(&{&1.uid, &1})

    claims
    |> Enum.filter(fn {former_uid, event} -> rows[former_uid] && rows[event.uid] end)
    |> Enum.group_by(fn {_uid, event} -> rows[event.uid] end, fn {uid, _event} -> rows[uid] end)
  end

  defp merge(_integration_id, twice) when map_size(twice) == 0, do: :ok

  defp merge(integration_id, twice) do
    kept = kept(integration_id)

    for {own, formers} <- twice do
      merged = Enum.reduce(formers, own, &add/2)

      ProviderCalendarEventSchema
      |> where([e], e.id == ^own.id)
      |> Repo.update_all(set: merged |> Map.take(@kept_on_row) |> Map.to_list())

      for former <- formers,
          kept?(kept, former.uid),
          do: rekey_kept(integration_id, former.uid, own.uid, preferred(former, own))
    end

    merged = for {own, formers} <- twice, former <- formers, into: %{}, do: {former.id, own.id}
    EventJobQueries.hand_over(merged)
    Repo.delete_all(where(ProviderCalendarEventSchema, [e], e.id in ^Map.keys(merged)))
    :ok
  end

  defp preferred(%{provider_event_id: id}, %{provider_event_id: id}), do: :own
  defp preferred(_former, _displaced), do: :former

  # `own` with what no read of the event gives a row back: its video, and what its
  # guests were told last, in a sequence they must never be sent a lower number of.
  # An email from either row goes out above what the guests hold (`SeriesEntries`),
  # so the row with the higher sequence is the one they were told from last. The
  # video and the last told of another event's row are not this event's.
  defp add(former, own), do: add(former, own, preferred(former, own))

  defp add(former, own, :former) do
    sequence = max(own.ical_sequence, former.ical_sequence)
    own |> Map.merge(Map.take(former, @kept_on_row)) |> Map.put(:ical_sequence, sequence)
  end

  defp add(former, own, :own) do
    video = if own.video_link || own.video_integration_id, do: own, else: former
    told = Enum.max_by([own, former], &{&1.last_notified_state != %{}, &1.ical_sequence})

    %{
      own
      | video_link: video.video_link,
        video_integration_id: video.video_integration_id,
        last_notified_state: told.last_notified_state,
        ical_sequence: max(own.ical_sequence, former.ical_sequence)
    }
  end

  # `preferred` is the uid whose choice counts when one was made for each.
  defp rekey_kept(integration_id, from_uid, to_uid, preferred) do
    Enum.each(@choices, &rekey_choice(&1, integration_id, from_uid, to_uid, preferred))
    UndeliveredUpdateQueries.rekey(integration_id, from_uid, to_uid)
    ChargedRecipientQueries.carry_over(integration_id, from_uid, to_uid)
    SeriesEntryQueries.refile(integration_id, from_uid, to_uid)
    EventJobQueries.rekey(integration_id, from_uid, to_uid)
  end

  # By way of a uid no event has: the new one of a row can be the former one of
  # another, and no two rows may share one even within a single update.
  defp rekey_rows(moves) do
    replaced = for %{replaced: %{id: id}} <- moves, do: id
    ids = Enum.map(moves, & &1.id)
    uids = Enum.map(moves, & &1.to)

    Repo.delete_all(where(ProviderCalendarEventSchema, [e], e.id in ^replaced))

    ProviderCalendarEventSchema
    |> where([e], e.id in ^ids)
    |> update([e], set: [uid: fragment("'moving:' || ?", e.id)])
    |> Repo.update_all([])

    ProviderCalendarEventSchema
    |> join(
      :inner,
      [e],
      m in fragment("SELECT * FROM unnest(?::bigint[], ?::text[]) AS m(id, uid)", ^ids, ^uids),
      on: m.id == e.id
    )
    |> update([e, m], set: [uid: m.uid])
    |> Repo.update_all([])
  end

  # The uids something is kept by, and the hashes of those a charge is.
  defp kept(integration_id) do
    choices =
      for schema <- @choices do
        schema
        |> where([c], c.calendar_integration_id == ^integration_id)
        |> select([c], c.provider_uid)
        |> Repo.all()
      end

    [
      EventJobQueries.event_uids(integration_id),
      UndeliveredUpdateQueries.event_uids(integration_id),
      SeriesEntryQueries.event_uids(integration_id),
      ChargedRecipientQueries.event_hashes(integration_id) | choices
    ]
    |> Enum.concat()
    |> MapSet.new()
  end

  defp kept?(kept, uid),
    do: uid in kept or ChargedRecipientSchema.event_hash(uid) in kept

  # A choice made for a row taken over counts for more than one made for the
  # row it replaces, and one made for a row that stays for more than one made
  # for the row merged into it, unless that one is the event's and the other not.
  defp rekey_choice(schema, integration_id, from_uid, to_uid, preferred) do
    choices = where(schema, [c], c.calendar_integration_id == ^integration_id)
    former = where(choices, [c], c.provider_uid == ^from_uid)
    own = where(choices, [c], c.provider_uid == ^to_uid)
    {counts, other} = if preferred == :former, do: {former, own}, else: {own, former}

    if Repo.exists?(counts), do: Repo.delete_all(other)
    Repo.update_all(former, set: [provider_uid: to_uid])
  end
end
