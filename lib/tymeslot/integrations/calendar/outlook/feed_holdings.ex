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

  Which feed's copy follows a fixed precedence: the default calendar's, then
  the account's other calendars', then those other people share with it;
  among equals the feed that holds the row keeps it, so its calendar never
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
  another calendar holds.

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
  alias Tymeslot.Integrations.Calendar.IntegrationCacheQueries
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarFeed
  alias Tymeslot.Integrations.Calendar.Outlook.EventAddress
  alias Tymeslot.Integrations.Calendar.Outlook.FeedCalendar
  alias Tymeslot.Integrations.Calendar.Outlook.Provider, as: OutlookProvider
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarLabelQueries
  alias Tymeslot.Integrations.Calendar.SeriesRules
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Repo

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
      {written, filed_uids} = claim(integration, writer, events, opts)

      # Through `Sync.upsert_cache/2` for the ownership flagging it adds.
      case Sync.upsert_cache(integration, written) do
        {:ok, _count} ->
          CalendarFeed.relabel(integration, feed_of(writer), filed_uids)
          written

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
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

    {for({event, decision} <- decided, decision not in [:yield, :refile], do: event),
     for({event, decision} <- decided, taken?(decision), do: event.uid)}
  end

  @doc """
  Applies `removals`, the events a read by `writer` reports gone: forgets
  the copies of them `writer` yielded, hands each row it stands for to a feed
  that yielded a copy of the same meeting, deletes the others, and
  reconciles the meetings linked to the removed events. Answers the uids of
  the rows that changed.
  """
  @spec remove(CalendarIntegrationSchema.t(), writer(), [removal()]) :: [String.t()]
  def remove(_integration, _writer, []), do: []

  def remove(%CalendarIntegrationSchema{} = integration, writer, removals) do
    integration = reload(integration)
    calendar = calendar(integration, writer)
    ranks = ranks(integration)
    ids = for %{provider_event_id: id} when is_binary(id) <- removals, do: id
    uids = for %{uid: uid} when is_binary(uid) <- removals, do: uid

    forget_yielded_events(integration, writer, ids)

    stood_for =
      for {uid, label, _event_id} <-
            ProviderCalendarLabelQueries.filed_matching(integration.id, ids, uids),
          stands_for?(writer, calendar, ranks, label),
          uniq: true,
          do: uid

    {handed, deleted} = hand_over(integration, stood_for, [calendar])
    ProviderCalendarEventQueries.delete_by_uids(integration.id, deleted)
    SeriesRules.forget_orphans(integration.id)

    # A uid names every copy of the meeting, so a meeting is reconciled by it
    # only when its row is gone; by the removed event's id always.
    refs = Enum.map(removals, &if(&1.uid in deleted, do: &1, else: %{&1 | uid: nil}))
    Sync.reconcile_deletions(integration, refs, delete_cache: false)

    handed ++ deleted
  end

  @doc """
  Hands the rows filed under `calendar_ids`, calendars no longer selected,
  to a selected feed that yielded a copy of the same meeting. Answers the
  uids of the rows handed over; the others are left where they are.
  """
  @spec release(CalendarIntegrationSchema.t(), [String.t()]) :: [String.t()]
  def release(%CalendarIntegrationSchema{} = integration, calendar_ids) do
    yielded_uids =
      integration
      |> holders(calendar_ids)
      |> Enum.flat_map(fn {_order, _calendar, yielded} -> Map.keys(yielded) end)
      |> Enum.uniq()

    filed_there =
      for {uid, {label, _event_id}} <-
            ProviderCalendarLabelQueries.filed(integration.id, yielded_uids),
          label in calendar_ids,
          do: uid

    {handed, _not_handed} = hand_over(integration, filed_there, calendar_ids)
    handed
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

  defp taken?(:take), do: true
  defp taken?({:displace, _label, _event_id}), do: true
  defp taken?(_decision), do: false

  defp refile(_integration, []), do: :ok

  defp refile(integration, uids) do
    ProviderCalendarLabelQueries.relabel(integration.id, FeedCalendar.id(integration), uids, [])
    :ok
  end

  # What the writer yields now, what it holds the row of now, and the copies
  # its takes displaced, each under the feed that wrote it.
  defp record(integration, writer, decided, replace?) do
    for {label, yielded} <- displaced(decided) do
      CalendarIntegrationWebhookQueries.update_yielded(integration, label, yielded, [])
    end

    with {:calendar, id} <- writer do
      yielded = for {event, d} <- decided, d in [:yield, :refile], into: %{}, do: copy(event)
      held = for {event, d} <- decided, d not in [:yield, :refile], do: event.uid

      if replace? or yielded != %{} or held != [],
        do:
          CalendarIntegrationWebhookQueries.update_yielded(integration, id, yielded, held,
            replace: replace?
          )
    end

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

  defp forget_yielded_events(integration, {:calendar, id}, event_ids) do
    forgotten = for {uid, event_id} <- yielded(integration, id), event_id in event_ids, do: uid

    if forgotten != [],
      do: CalendarIntegrationWebhookQueries.update_yielded(integration, id, %{}, forgotten)
  end

  defp forget_yielded_events(_integration, _writer, _event_ids), do: :ok

  # Each of `uids`, a row to be handed over, to the selected feeds outside
  # `excluded` that yielded a copy of it, tried in order of precedence: read
  # again from the first copy that can be read, and filed under its
  # calendar. A copy Graph no longer has is forgotten and the next tried. A
  # copy that cannot be read for now (a timeout, an open breaker) takes the
  # row as it is, filed under its calendar with its event id, so the row
  # stays and its next change or removal reaches it. Answers the rows handed
  # over and the ones no selected feed holds a copy of.
  defp hand_over(_integration, [], _excluded), do: {[], []}

  defp hand_over(integration, uids, excluded) do
    candidates = holders(integration, excluded)

    {handed, gone} =
      Enum.split_with(uids, fn uid ->
        copies =
          for {_order, calendar, %{^uid => event_id}} <- candidates, do: {calendar, event_id}

        hand_one(integration, uid, copies) == :handed
      end)

    if handed != [], do: Sync.invalidate_cache_for_user(integration)
    {handed, gone}
  end

  defp hand_one(_integration, _uid, []), do: :gone

  defp hand_one(integration, uid, [{calendar, event_id} | others]) do
    outcome = read_copy(integration, calendar, uid, event_id)

    if outcome == :unreadable,
      do: ProviderCalendarLabelQueries.hand_to(integration.id, uid, calendar, event_id)

    CalendarIntegrationWebhookQueries.update_yielded(integration, calendar, %{}, [uid])

    case outcome do
      :gone -> hand_one(integration, uid, others)
      _read_or_kept -> :handed
    end
  end

  defp read_copy(integration, calendar, uid, event_id) do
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
           OutlookProvider.normalise_events([raw], context),
         {:ok, _events} <- put_copy(integration, calendar, uid, events) do
      :read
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

        :unreadable
    end
  end

  defp put_copy(integration, calendar, uid, events) do
    IntegrationCacheQueries.under_lock(integration.id, fn ->
      case Sync.upsert_cache(integration, events) do
        {:ok, _count} ->
          ProviderCalendarLabelQueries.relabel(integration.id, calendar, [uid], [])
          events

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
  end

  # The selected feeds outside `excluded` that yielded copies, in order of
  # precedence, each with its copies.
  defp holders(integration, excluded) do
    ranks = ranks(integration)
    feeds = Map.get(integration, :graph_calendar_feeds) || %{}

    order =
      integration
      |> CalendarFeed.calendar_feeds()
      |> Enum.map(fn {:calendar, id} -> id end)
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

  defp yielded(integration, calendar),
    do: get_in(Map.get(integration, :graph_calendar_feeds) || %{}, [calendar, "yielded"]) || %{}

  # Lower is higher precedence: the default calendar, the account's own,
  # then those other people share with it. Only the calendars a feed reads.
  defp ranks(integration) do
    for {:calendar, id} <- CalendarFeed.calendar_feeds(integration),
        into: %{FeedCalendar.id(integration) => 0},
        do: {id, if(EventAddress.calendar(integration, id), do: 2, else: 1)}
  end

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
