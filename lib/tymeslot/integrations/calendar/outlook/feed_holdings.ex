defmodule Tymeslot.Integrations.Calendar.Outlook.FeedHoldings do
  @moduledoc """
  Which of an Outlook integration's feeds (`Outlook.CalendarFeed`) a cached
  row stands for, when more than one of them holds a copy of the same
  meeting.

  The cache keeps one row per iCalendar UID, and every attendee's copy of a
  meeting carries the meeting's UID: the account's own copy and the copy in
  a colleague's calendar it views are two Graph events, each with its own
  id and reached its own way (`Outlook.EventAddress`), but one row. So a row
  is always one feed's copy, whole: its content, its event id and the
  calendar it is filed under come from the same read, and an edit through
  it reaches the event it shows.

  Which feed's copy follows a fixed precedence (`ranks/1`): the calendars
  that block availability before those that do not, since the cached reads
  of busy time take in only rows filed under a blocking calendar
  (`AvailabilityView.rules/1`); within each, the default calendar's, then
  the account's other calendars', then those other people share with it.
  Among equals the feed that holds the row keeps it, so its calendar never
  flips from one feed's read to the next. A feed reading a copy of a row
  another feed of higher or equal precedence stands for yields it: it keeps
  the copy's event id under its own feed (`"yielded"`, by uid) and leaves
  the row alone. A feed of higher precedence takes the row, and the feed
  whose copy it displaces is recorded as yielding it.

  A removal touches only the rows the removing feed stands for. When the
  copy a row stands for is removed but another selected feed yielded one of
  the same meeting, the row is handed to that feed, read again from its
  copy, rather than deleted; so is a row whose calendar is no longer
  selected. The yielding feeds are tried in order of precedence, passing
  over a copy Graph no longer has. A copy that cannot be read for now still
  takes the row, as it was, so a passing failure never deletes a meeting
  another calendar holds. So does a copy left unread because one removal
  reads only so many: a series removed is a removal of each of its
  occurrences, and each read counts against the circuit breaker every
  Outlook account shares.

  A row that comes to stand for another copy loses what the organiser chose for
  the copy it stood for, its colour and its busy or free choice: a colleague's
  copy marked free would otherwise open the account's own time for booking.

  A change notification names an event in the account's own mailbox but not
  the calendar holding it, so it takes rows as the default feed does
  (`:notification`) and files them under the default calendar, except that a
  row written from the same event keeps its calendar. A row filed under a
  calendar feed's calendar but written from another event than that feed's
  copy was filed there by a notification before these rules held: it is
  taken for the account's own copy and filed under the default calendar,
  and the feed yields.
  """

  require Logger

  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationWebhookQueries
  alias Tymeslot.Integrations.Calendar.EventCopies
  alias Tymeslot.Integrations.Calendar.FormerUidQueries
  alias Tymeslot.Integrations.Calendar.IntegrationCacheQueries
  alias Tymeslot.Integrations.Calendar.Outlook.CachedUids
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarFeed
  alias Tymeslot.Integrations.Calendar.Outlook.EventAddress
  alias Tymeslot.Integrations.Calendar.Outlook.FeedCalendar
  alias Tymeslot.Integrations.Calendar.Outlook.MissingBookings
  alias Tymeslot.Integrations.Calendar.Outlook.Provider, as: OutlookProvider
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarLabelQueries
  alias Tymeslot.Integrations.Calendar.Selection
  alias Tymeslot.Integrations.Calendar.SeriesRules
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Repo

  # The most copies one removal or release reads again (see `read_copies/3`).
  @reads_per_hand_over 20

  # The places a calendar can take among those blocking alike: the default,
  # the account's own, the shared (`ranks/1`).
  @places 3

  @typedoc "What writes rows: one of the feeds, or a change notification."
  @type writer :: CalendarFeed.t() | :notification

  @typedoc "A removal Graph reported: the event's id, and its uid when known."
  @type removal :: %{provider_event_id: String.t() | nil, uid: String.t() | nil}

  @doc """
  Writes to the cache the copies of `events`, a read by `writer` normalised
  under its calendar, whose rows `writer` stands for (see the moduledoc), and
  files them under its calendar; records what it yields and what it
  displaces. With `replace: true`, for a bootstrap, what `writer` yielded
  before is forgotten: the read lists every copy it still holds. Answers the
  events written.

  An event has one row, whichever uid it was cached under before
  (`Outlook.CachedUids`): that is settled first, for the copies `writer`
  yields as well, which leave the row they yield as it is.

  Deciding, writing and filing run as one, under the integration cache lock
  (`IntegrationCacheQueries.under_lock/2`): two writers deciding on the same
  uid at once would both take its row, and one's copy would end filed under
  the other's calendar, where no removal of either could find it.
  """
  @spec write(CalendarIntegrationSchema.t(), writer(), [map()], keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def write(integration, writer, events, opts \\ [])

  def write(_integration, _writer, [], _opts), do: {:ok, []}

  def write(%CalendarIntegrationSchema{} = integration, writer, events, opts) do
    IntegrationCacheQueries.under_lock(integration.id, fn ->
      # Before the uids are settled, which files under them what was chosen for
      # the events about to take the rows.
      forget_displaced_choices(integration, writer, events)

      # Through `Sync.upsert_cache/2` for the ownership flagging it adds.
      with {:ok, events} <-
             CachedUids.settle(integration.id, events, takes_row(integration, writer)),
           {written, filed_uids} = claim(integration, writer, events, opts),
           {:ok, _count} <- Sync.upsert_cache(integration, written) do
        CalendarFeed.relabel(integration, feed_of(writer), filed_uids)
        written
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp forget_displaced_choices(integration, writer, events) do
    calendar = calendar(integration, writer)
    takes_row? = takes_row(integration, writer)
    filed = ProviderCalendarLabelQueries.filed(integration.id, Enum.map(events, & &1.uid))

    displaced =
      for %{uid: uid, provider_event_id: event_id} = event <- events,
          at = filed[uid],
          not EventCopies.same_event?(integration, at, {calendar, event_id}),
          takes_row?.(event, at),
          do: uid

    FormerUidQueries.forget_choices(integration.id, displaced)
  end

  defp feed_of(:notification), do: :default
  defp feed_of(feed), do: feed

  defp claim(integration, writer, events, opts) do
    calendar = calendar(integration, writer)
    ranks = ranks(integration)
    filed = ProviderCalendarLabelQueries.filed(integration.id, Enum.map(events, & &1.uid))

    decided =
      Enum.map(events, &{&1, decide(writer, calendar, ranks, &1, Map.get(filed, &1.uid))})

    refile(integration, for({event, :refile} <- decided, do: event.uid))
    record(integration, writer, decided, Keyword.get(opts, :replace, false))
    watch_replaced(integration, decided, filed)

    {for({event, decision} <- decided, decision not in [:yield, :refile], do: event),
     for({event, decision} <- decided, taken?(decision), do: event.uid)}
  end

  # A row about to show another event of the same meeting loses the only link
  # from its old event's id to the UID a booking on that event is looked for by.
  defp watch_replaced(integration, decided, filed) do
    replaced =
      for {event, decision} <- decided,
          taken?(decision),
          {_label, event_id} <- [Map.get(filed, event.uid)],
          is_binary(event_id) and event_id != event.provider_event_id,
          do: %{provider_event_id: event_id, uid: event.uid}

    with {:error, reason} <- MissingBookings.watch(integration, replaced),
         do: Repo.rollback(reason)
  end

  @doc """
  Applies `removals`, the events a read by `writer` reports gone, but for
  the events of live bookings: a job looks each of those up first
  (`Outlook.MissingBookings`), and their rows stay until it has. The others
  are applied at once (`forget/3`). Answers the uids of the rows that changed,
  or `{:error, reason}`, when the removals have to be reported again.

  `{:error, :account_changed}` when the integration has been connected to
  another account since `integration` was read: what is gone from the one says
  nothing of the other.
  """
  @spec remove(CalendarIntegrationSchema.t(), writer(), [removal()]) ::
          {:ok, [String.t()]} | {:error, term()}
  def remove(_integration, _writer, []), do: {:ok, []}

  def remove(integration, writer, removals) do
    current = reload(integration)

    if current.provider_account_id == integration.provider_account_id do
      with {:ok, unlinked} <- MissingBookings.hold_back(current, writer, removals),
           do: forget(integration, writer, unlinked)
    else
      {:error, :account_changed}
    end
  end

  @doc """
  Forgets the events `removals` name, which a read by `writer` reported gone:
  forgets the copies of them `writer` yielded, hands each row it stands for to
  a feed that yielded a copy of the same meeting, and deletes the others.
  Leaves the meetings linked to them alone. Answers the uids of the rows that
  changed, or `{:error, reason}` when nothing has.

  The copies a row may be handed to are read from Graph first, and the rows
  are then handed over or deleted under the integration cache lock, each
  only if it is still filed as it was when chosen: a feed that has taken the
  row since, with a copy of its own, keeps it.
  """
  @spec forget(CalendarIntegrationSchema.t(), writer(), [removal()]) ::
          {:ok, [String.t()]} | {:error, term()}
  def forget(_integration, _writer, []), do: {:ok, []}

  def forget(%CalendarIntegrationSchema{} = integration, writer, removals) do
    integration = reload(integration)
    calendar = calendar(integration, writer)
    ids = for %{provider_event_id: id} when is_binary(id) <- removals, do: id
    stood_for = stood_for(integration, writer, calendar, ids, removals)
    read = read_copies(integration, Map.keys(stood_for), [calendar])

    with {:ok, {handed, deleted}} <-
           locked(integration, fn locked ->
             forget_yielded_events(locked, calendar, ids)
             {handed, gone} = hand_over(locked, stood_for, [calendar], read)
             ProviderCalendarEventQueries.delete_by_uids(integration.id, gone)
             {handed, gone}
           end) do
      if handed != [], do: Sync.invalidate_cache_for_user(integration)
      SeriesRules.forget_orphans(integration.id)
      {:ok, handed ++ deleted}
    end
  end

  # The rows `removals` name that `writer` stands for, each with where it is
  # filed: `{calendar, event id}` by uid.
  defp stood_for(integration, writer, calendar, ids, removals) do
    ranks = ranks(integration)
    uids = for %{uid: uid} when is_binary(uid) <- removals, do: uid

    for {uid, label, event_id} <-
          ProviderCalendarLabelQueries.filed_matching(integration.id, ids, uids),
        stands_for?(writer, calendar, ranks, label),
        into: %{},
        do: {uid, {label, event_id}}
  end

  @doc """
  Hands the rows filed under `calendar_ids`, calendars no longer selected,
  to a selected feed that yielded a copy of the same meeting, as `forget/3`
  hands rows over. Answers the uids of the rows handed over; the others are
  left where they are. `{:error, reason}` when the hand-over failed and
  nothing was handed: the rows other feeds hold copies of are still filed
  under `calendar_ids`, and must not be dropped with them.
  """
  @spec release(CalendarIntegrationSchema.t(), [String.t()]) ::
          {:ok, [String.t()]} | {:error, term()}
  def release(%CalendarIntegrationSchema{} = integration, calendar_ids) do
    yielded_uids =
      integration
      |> holders(calendar_ids)
      |> Enum.flat_map(fn {_order, _calendar, yielded} -> Map.keys(yielded) end)
      |> Enum.uniq()

    filed_there =
      for {uid, {label, _event_id} = filed} <-
            ProviderCalendarLabelQueries.filed(integration.id, yielded_uids),
          label in calendar_ids,
          into: %{},
          do: {uid, filed}

    read = read_copies(integration, Map.keys(filed_there), calendar_ids)

    with {:ok, {handed, _not_handed}} <-
           locked(integration, &hand_over(&1, filed_there, calendar_ids, read)) do
      if handed != [], do: Sync.invalidate_cache_for_user(integration)
      {:ok, handed}
    end
  end

  # The decision for one copy, given the row its uid has (see the moduledoc).
  defp decide(_writer, _calendar, _ranks, _event, nil), do: :take

  defp decide(:notification, _calendar, _ranks, %{provider_event_id: id}, {_label, id}),
    do: :keep

  defp decide(_writer, _calendar, _ranks, %{provider_event_id: id}, {_label, id}), do: :take

  defp decide(writer, calendar, ranks, _event, {label, event_id}) do
    cond do
      not Map.has_key?(ranks, label) -> :take
      label == calendar and match?({:calendar, _id}, writer) -> :refile
      label == calendar -> :take
      Map.fetch!(ranks, calendar) < Map.fetch!(ranks, label) -> {:displace, label, event_id}
      true -> :yield
    end
  end

  # For `CachedUids.settle/3`, by the same decision as the write that follows.
  defp takes_row(integration, writer) do
    calendar = calendar(integration, writer)
    ranks = ranks(integration)

    fn event, filed -> writer |> decide(calendar, ranks, event, filed) |> taken?() end
  end

  defp taken?(:take), do: true
  defp taken?({:displace, _label, _event_id}), do: true
  defp taken?(_decision), do: false

  defp refile(_integration, []), do: :ok

  defp refile(integration, uids) do
    ProviderCalendarLabelQueries.relabel(integration.id, FeedCalendar.id(integration), uids, [])
    :ok
  end

  # What the writer yields now, what it holds the row of now, and the copies
  # its takes displaced, each under the calendar of the feed that wrote it:
  # the default calendar's for a notification, whose copy is the account's
  # own.
  defp record(integration, writer, decided, replace?) do
    for {label, yielded} <- displaced(decided) do
      CalendarIntegrationWebhookQueries.update_yielded(integration, label, yielded, [])
    end

    yielded = for {event, d} <- decided, d in [:yield, :refile], into: %{}, do: copy(event)
    held = for {event, d} <- decided, d not in [:yield, :refile], do: event.uid

    if replace? or yielded != %{} or held != [],
      do:
        CalendarIntegrationWebhookQueries.update_yielded(
          integration,
          calendar(integration, writer),
          yielded,
          held,
          replace: replace?
        )

    :ok
  end

  defp displaced(decided) do
    decided
    |> Enum.flat_map(fn
      {event, {:displace, label, event_id}} when is_binary(event_id) ->
        [{label, {event.uid, event_id}}]

      _other ->
        []
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {label, copies} -> {label, Map.new(copies)} end)
  end

  defp copy(event), do: {event.uid, event.provider_event_id}

  defp stands_for?(:notification, _calendar, _ranks, _label), do: true

  defp stands_for?(_writer, calendar, ranks, label),
    do: label == calendar or not Map.has_key?(ranks, label)

  defp forget_yielded_events(integration, calendar, event_ids) do
    forgotten =
      for {uid, event_id} <- yielded(integration, calendar), event_id in event_ids, do: uid

    if forgotten != [],
      do: CalendarIntegrationWebhookQueries.update_yielded(integration, calendar, %{}, forgotten)
  end

  # What Graph has of the yielded copies of the rows `uids`, a removal or a
  # release is about to hand over, read before the cache lock is taken (see
  # `hand_over/4`), keyed `{uid, {calendar, event_id}}`: `{:read, events}`,
  # `:gone`, or `:unread`. Each row's copies are read in order of precedence
  # up to the first that is not gone, and no more than
  # `@reads_per_hand_over` reads in all (see the moduledoc): a removal names
  # each occurrence of a series, and a release every row the calendar holds,
  # so one pass can name hundreds of rows. A copy left unread takes its row
  # as it is (see `hand_over/4`); its next change or removal reaches it.
  defp read_copies(_integration, [], _excluded), do: %{}

  defp read_copies(integration, uids, excluded) do
    candidates = holders(integration, excluded)

    {read, _reads_left} =
      Enum.reduce(uids, {%{}, @reads_per_hand_over}, fn uid, acc ->
        read_until_found(integration, uid, copies_of(candidates, uid), acc)
      end)

    read
  end

  defp read_until_found(_integration, _uid, _copies, {_read, 0} = acc), do: acc
  defp read_until_found(_integration, _uid, [], acc), do: acc

  defp read_until_found(integration, uid, [copy | others], {read, reads_left}) do
    outcome = read_copy(integration, uid, copy)
    acc = {Map.put(read, {uid, copy}, outcome), reads_left - 1}

    case outcome do
      :gone -> read_until_found(integration, uid, others, acc)
      _read_or_unread -> acc
    end
  end

  # Hands each row of `filed` (uid => the calendar and event id it was filed
  # with when chosen) to the selected feeds outside `excluded` that yielded a
  # copy of it, in order of precedence, given what `read_copies/3` read of
  # them. Runs under the cache lock, on `integration` as it stands there: a
  # row filed otherwise by now was written by a feed since, and is left to
  # it, and only copies still yielded are handed the row. The first copy not
  # gone takes the row, read again from it when it was read, or else as it
  # is, filed under its calendar with its event id, so a passing failure
  # never deletes a meeting another calendar holds. A gone copy is
  # forgotten. Answers the rows handed over and those no selected feed holds
  # a copy of, which are left where they are.
  defp hand_over(integration, filed, excluded, read) do
    candidates = holders(integration, excluded)
    current = ProviderCalendarLabelQueries.filed(integration.id, Map.keys(filed))

    still_filed = for {uid, at} <- filed, Map.get(current, uid) == at, do: uid

    Enum.split_with(
      still_filed,
      &(hand_one(integration, {&1, filed[&1]}, copies_of(candidates, &1), read) == :handed)
    )
  end

  defp hand_one(_integration, _row, [], _read), do: :gone

  defp hand_one(integration, {uid, at} = row, [{calendar, event_id} = copy | others], read) do
    # Gone, or about to stand for the row: either way no longer yielded.
    CalendarIntegrationWebhookQueries.update_yielded(integration, calendar, %{}, [uid])

    case Map.get(read, {uid, copy}, :unread) do
      :gone ->
        hand_one(integration, row, others, read)

      {:read, events} ->
        forget_others_choices(integration, uid, at, copy)
        put_copy(integration, calendar, uid, events)

      :unread ->
        forget_others_choices(integration, uid, at, copy)
        ProviderCalendarLabelQueries.hand_to(integration.id, uid, calendar, event_id)
        :handed
    end
  end

  defp forget_others_choices(integration, uid, at, copy) do
    if not EventCopies.same_event?(integration, at, copy),
      do: FormerUidQueries.forget_choices(integration.id, [uid])
  end

  defp copies_of(candidates, uid),
    do: for({_order, calendar, %{^uid => event_id}} <- candidates, do: {calendar, event_id})

  defp read_copy(integration, uid, {calendar, event_id}) do
    api = Config.outlook_calendar_api_module()
    address = EventAddress.calendar(integration, calendar)
    opts = if address, do: [calendar_id: address], else: []

    context = %{
      calendar_integration_id: integration.id,
      provider_calendar_id: calendar,
      synced_at: DateTime.utc_now(:microsecond)
    }

    with {:ok, %{} = raw} <- api.get_event(integration, event_id, opts),
         {:ok, [%{uid: ^uid} | _rest] = events} <-
           OutlookProvider.normalise_events([raw], context) do
      {:read, events}
    else
      # Gone, or no longer a copy of this meeting.
      {:error, :not_found, _message} ->
        :gone

      {:ok, _not_this_meeting} ->
        :gone

      failure ->
        Logger.info("Outlook cached event could not be read again from another calendar",
          calendar_integration_id: integration.id,
          error: LogFormat.reason(failure)
        )

        :unread
    end
  end

  # Inside the cache lock already.
  defp put_copy(integration, calendar, uid, events) do
    case Sync.upsert_cache(integration, events) do
      {:ok, _count} ->
        ProviderCalendarLabelQueries.relabel(integration.id, calendar, [uid], [])
        :handed

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  # Runs `fun` under the integration cache lock, given the integration as it
  # stands there. When the transaction fails nothing has changed.
  defp locked(integration, fun) do
    case IntegrationCacheQueries.under_lock(integration.id, fn -> fun.(reload(integration)) end) do
      {:ok, _outcome} = done ->
        done

      {:error, reason} = failed ->
        Logger.warning("Outlook cached rows could not be handed over or removed",
          calendar_integration_id: integration.id,
          error: LogFormat.reason(reason)
        )

        failed
    end
  end

  # The selected feeds outside `excluded` that yielded copies, in order of
  # precedence, each with its copies. The default feed's are kept under the
  # default calendar's id.
  defp holders(integration, excluded) do
    ranks = ranks(integration)
    feeds = Map.get(integration, :graph_calendar_feeds) || %{}

    order =
      [:default | CalendarFeed.calendar_feeds(integration)]
      |> Enum.map(&CalendarFeed.calendar_id(integration, &1))
      |> Enum.with_index()
      |> Map.new()

    for {calendar, %{"yielded" => %{} = yielded}} <- feeds,
        yielded != %{},
        Map.has_key?(order, calendar),
        calendar not in excluded do
      {{Map.fetch!(ranks, calendar), Map.fetch!(order, calendar)}, calendar, yielded}
    end
    |> Enum.sort_by(&elem(&1, 0))
  end

  @doc """
  The uids of the meetings a selected calendar that blocks availability,
  other than `calendar_ids`, holds a copy of while the row is filed
  elsewhere: with that row gone, their time would still be taken.
  """
  @spec held_elsewhere(CalendarIntegrationSchema.t(), [String.t()]) :: MapSet.t(String.t())
  def held_elsewhere(integration, calendar_ids) do
    for {{rank, _order}, _calendar, yielded} <- holders(integration, calendar_ids),
        rank < @places,
        uid <- Map.keys(yielded),
        into: MapSet.new(),
        do: uid
  end

  defp yielded(integration, calendar),
    do: get_in(Map.get(integration, :graph_calendar_feeds) || %{}, [calendar, "yielded"]) || %{}

  @doc """
  The precedence of the integration's feeds, by the id of the calendar each
  reads (see the moduledoc): lower ranks higher. Only the calendars a feed
  reads.
  """
  @spec ranks(CalendarIntegrationSchema.t()) :: %{String.t() => non_neg_integer()}
  def ranks(integration) do
    blocking = for entry <- Selection.blocking_calendars(integration.calendar_list), do: entry.id
    default = FeedCalendar.id(integration)

    for {:calendar, id} <- CalendarFeed.calendar_feeds(integration),
        into: %{default => rank(default in blocking, 0)},
        do: {id, rank(id in blocking, if(EventAddress.calendar(integration, id), do: 2, else: 1))}
  end

  defp rank(blocking?, place), do: if(blocking?, do: place, else: @places + place)

  defp calendar(integration, :notification), do: FeedCalendar.id(integration)
  defp calendar(integration, feed), do: CalendarFeed.calendar_id(integration, feed)

  # The yielded copies another feed recorded earlier in the same sync.
  defp reload(integration) do
    case CalendarIntegrationQueries.get(integration.id) do
      {:ok, reloaded} -> reloaded
      _gone_or_unreadable -> integration
    end
  end
end
