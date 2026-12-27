defmodule Tymeslot.Meetings.AttendeeNotifications.SeriesIdentity do
  @moduledoc """
  Which entry in a guest's calendar an attendee email about an occurrence of
  a recurring event changes.

  Every attachment is a single event (`Tymeslot.Emails.Shared.CalendarEventContent.ics_details/2`),
  so a guest's calendar holds one entry per occurrence it was emailed about,
  each under its own UID. The invitation sent when the grid created the
  series is the exception: it describes the series' first occurrence under
  the UID the provider reported for the series as a whole
  (`Tymeslot.Integrations.Calendar.CreatedEvent.cache_uid/1`), while the
  cache files that occurrence, like every other, under a uid of its own. An
  email about it under the occurrence's uid would add a second entry beside
  the invitation's instead of changing it.

  So the series' first occurrence is addressed by the series' UID
  (`entry_uid/1`), and every other occurrence by its own. The series' UID is:

    * Google: the series' `iCalUID`, which the occurrence's raw event
      carries.
    * Outlook: the master's `iCalUId`, stored with its repeat rule
      (`Tymeslot.Integrations.Calendar.SeriesRules.ical_uid/2`), since every
      occurrence has one of its own.
    * CalDAV: the resource's UID, kept in the occurrence's metadata.

  An email about the whole series sent from another occurrence changes the
  invitation's entry too (`series_entry/2`): an edit of all of them moves it
  as far as it moved the occurrence, along with every other occurrence's
  entry the guest was sent (`moved_entries/2`), and a cancellation of every
  occurrence removes them all (`cancelled_entries/1`). An edit of one
  occurrence and every following one does the same for those, which are a series
  of their own by then, and a guest an edit takes off all of them loses each
  they hold (`written_entries/1`). Which entries the guest was sent is
  recorded as each email goes out (`SeriesEntries`), since a write to the whole
  series drops the rows that would otherwise tell. The record also says which
  guests hold each entry, and an edit of every occurrence changes for each guest
  only those they hold (`held_by/2`).

  An event or a series moved to another calendar is filed there under a new
  UID, while its guests keep the entry they were sent. `SeriesEntries` records
  which UID that is, and every UID answered here is the one the guests hold
  (`held_entries/1` and `Tymeslot.Meetings.AttendeeNotifications.MovedEntries`).

  An Exchange item is addressed by its item id: the invitation of an event
  created here goes out before its iCalendar UID is known, and a sync then
  caches it under that UID (`Tymeslot.Integrations.Calendar.Exchange.StandInQueries`).

  A single event, a master's own row, or an occurrence whose series' UID or
  first start cannot be told keeps its own uid.
  """

  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.ProviderCalendarSeriesQueries
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.Recurrence.Occurrence
  alias Tymeslot.Integrations.Calendar.Recurrence.SeriesStart
  alias Tymeslot.Integrations.Calendar.SeriesRules
  alias Tymeslot.Meetings.AttendeeNotifications.LastNotifiedState
  alias Tymeslot.Meetings.AttendeeNotifications.Recipients
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntries
  alias Tymeslot.Utils.DateTimeUtils
  alias Tymeslot.Utils.MapKeys

  @typedoc """
  A further entry an email's attachment changes: its UID and timing, a
  `Date` pair (end exclusive) for an all-day series, UTC instants otherwise.

  `:filed_uid` is the UID its event is filed under, which differs from the
  guest's `:uid` once the event was moved to another calendar.

  `:held_by` are the addresses of the guests who hold the entry, nil when any
  guest may (`SeriesEntries`).

  `:sent_sequence` is the SEQUENCE the guest was last sent for the entry, as
  the cached row of the occurrence it describes records it (nil when that
  row is not cached), which can be higher than the event's own: an
  occurrence emailed about on its own advances only its own row. `:sequence`
  is the SEQUENCE the email sends the entry at, set by the caller from it
  (`Tymeslot.Meetings.AttendeeNotifications`), and carried in the job's arg.
  """
  @type entry :: %{
          required(:uid) => String.t(),
          required(:start) => Date.t() | DateTime.t(),
          required(:end) => Date.t() | DateTime.t(),
          optional(:filed_uid) => String.t(),
          optional(:held_by) => [String.t()] | nil,
          optional(:sent_sequence) => non_neg_integer() | nil,
          optional(:sequence) => non_neg_integer() | nil
        }

  @day 86_400

  # The original start Google ends an occurrence's uid with.
  @google_stamp ~r/\A(.+)_\d{8}(?:T\d{6}Z)?\z/

  @doc """
  The UID of the guest's entry for `event`: its series' UID for the series'
  first occurrence, its item id on Exchange, its own uid otherwise; or the
  one that UID replaced when the event was moved from another calendar.
  `event` is the cached row, or a map naming its integration and uid, which
  is read back, or the event as a write to its series left it, which says so
  itself (`:guest_entry`).
  """
  @spec entry_uid(map()) :: String.t() | nil
  def entry_uid(%{guest_entry: %{uid: uid}}), do: uid

  def entry_uid(event) do
    row = row(event)
    held_uid(row, SeriesEntries.recorded(row))
  end

  @doc """
  `entry_uid/1` for the cached row `row`, given the entries `recorded` for its
  series. One no email named yet is `row`'s own, or a variant of it where the
  guests hold that UID as another occurrence's (`SeriesEntries.free_uid/3`).
  """
  @spec held_uid(map(), [entry()]) :: String.t() | nil
  def held_uid(row, recorded) do
    filed_uid = filed_uid(row)

    SeriesEntries.held_uid(recorded, filed_uid) ||
      SeriesEntries.free_uid(row, own_uid(row), filed_uid)
  end

  @doc """
  The UID `event` is filed under where it is now, which its record finds it
  by once it was moved: the series' UID for the series' first occurrence, its
  item id on Exchange, its own uid otherwise.

  Outlook gives a copied series' occurrences uids of their own, which say
  nothing of the ones they were copied from. So an occurrence there is filed
  under its series' UID and the slot the series put it in
  (`Tymeslot.Integrations.Calendar.Recurrence.Occurrence.original_start/1`),
  which the copy keeps, the way Google writes its uids.
  """
  @spec filed_uid(map()) :: String.t() | nil
  def filed_uid(%{guest_entry: %{filed_uid: filed_uid}}), do: filed_uid

  def filed_uid(event) do
    row = row(event)
    outlook_slot_uid(row) || own_uid(row)
  end

  defp own_uid(row) do
    case first_occurrence(row) do
      {:first, series_uid, _first} -> series_uid
      _other -> exchange_item_id(row) || Map.get(row, :uid)
    end
  end

  defp outlook_slot_uid(row) do
    with "outlook" <- to_string(Map.get(row, :provider)),
         {:other, series_uid, _first} <- first_occurrence(row) do
      slot_uid(series_uid, row)
    else
      _filed_by_its_uid -> nil
    end
  end

  defp slot_uid(series_uid, row) do
    case SeriesStart.slot_of_cached(row) do
      %Date{} = date -> "#{series_uid}_#{Calendar.strftime(date, "%Y%m%d")}"
      %DateTime{} = at -> "#{series_uid}_#{Calendar.strftime(at, "%Y%m%dT%H%M%SZ")}"
      nil -> nil
    end
  end

  @doc """
  `event`'s own entry as an email sends it, under `uid` at `sequence`, for
  `SeriesEntries.record/3`.
  """
  @spec sent_entry(map(), String.t() | nil, non_neg_integer()) :: map()
  def sent_entry(event, uid, sequence),
    do:
      event |> timing() |> Map.merge(%{uid: uid, filed_uid: filed_uid(event), sequence: sequence})

  defp exchange_item_id(row),
    do: if(ProviderConfig.ews?(Map.get(row, :provider)), do: Map.get(row, :provider_event_id))

  @doc """
  The invitation's entry for the series `original` (the occurrence an email
  about every occurrence was sent from, as it was) belongs to, when that is
  not `original`'s own entry already. `updated` is that occurrence as an
  edit of all of them left it, which moves the entry by as much as it moved
  the occurrence; nil for a cancellation, which leaves it where it was.
  """
  @spec series_entry(map(), map() | nil) :: entry() | nil
  def series_entry(original, updated \\ nil) do
    row = row(original)
    now = updated || original

    with {:other, series_uid, first} <- first_occurrence(row),
         {:ok, moved_by} <- moved_by(original, now),
         {:ok, duration} <- duration(now) do
      start = move(first, moved_by)

      %{
        uid: row |> SeriesEntries.recorded() |> SeriesEntries.held_uid(series_uid) || series_uid,
        filed_uid: series_uid,
        start: start,
        end: lasting(start, duration),
        sent_sequence: first_sent_sequence(row, first)
      }
    else
      _none -> nil
    end
  end

  @doc """
  Every entry besides `event`'s own that a cancellation of the whole series
  it belongs to removes from a guest's calendar: the invitation's
  (`series_entry/2`), every other entry an email recorded for the series
  (`SeriesEntries`), and that of each other cached occurrence an email went
  out about on its own (one with a notified state or revision), which the
  guest holds under its own UID. The record survives a write to the whole
  series, which drops the series' rows; the rows cover what was emailed
  before entries were recorded. An entry nobody holds any more is left out.
  """
  @spec cancelled_entries(map()) :: [entry()]
  def cancelled_entries(event) do
    row = row(event)
    recorded = SeriesEntries.recorded(row)

    [series_entry(row) | recorded ++ emailed_occurrences(row, recorded)]
    |> others(held_uid(row, recorded))
    |> Enum.reject(&(&1.held_by == []))
  end

  @doc """
  Every entry besides `event`'s own that is recorded for the series a write to
  all of it, or to `event` and every following occurrence, left `event` in
  (`:guest_entry`); none for an event no such write answered.
  """
  @spec written_entries(map()) :: [entry()]
  def written_entries(%{guest_entry: %{}} = event),
    do: event |> SeriesEntries.recorded() |> others(entry_uid(event))

  def written_entries(_event), do: []

  @doc """
  Every entry the guests of `event`, or of the series it belongs to, may
  hold: the invitation's, or `event`'s own outside a series, and those of
  every occurrence emailed about on its own (`cancelled_entries/1`).
  """
  @spec held_entries(map()) :: [entry()]
  def held_entries(event) do
    row = row(event)
    recorded = SeriesEntries.recorded(row)
    invited = List.wrap(series_entry(row) || own_entry(row, recorded))

    # The cached rows first: a date moved on its own untold is not where its
    # record says, and a record can hold a wrong time.
    others(invited ++ cached_occurrences(row, recorded) ++ recorded, nil)
  end

  @doc """
  Every entry besides `original`'s own that an edit of every occurrence of
  the series `original` belongs to, or of `original` and every following one,
  changes, `updated` being `original` as the edit left it: the invitation's
  (`series_entry/2`), and every other entry an email recorded for the series.
  Read from the record, which the edit's write leaves complete, each entry where
  the edit put it (`MovedEntries.rewritten/4`): by the time the email is built
  the series' rows are gone, or a sync has brought them back. Where no such
  write answered `updated`, each entry is moved here (`moved/3`).
  """
  @spec moved_entries(map(), map()) :: [entry()]
  def moved_entries(_original, %{guest_entry: %{}} = updated), do: written_entries(updated)

  def moved_entries(original, updated) do
    recorded = original |> row() |> SeriesEntries.recorded()

    others(
      [series_entry(original, updated) | Enum.map(recorded, &moved(&1, original, updated))],
      entry_uid(original)
    )
  end

  @doc """
  `entry` as an edit of its occurrence leaves it: moved as far as the edit moved
  `original` to `updated` on the wall clock of the series' zone, as the calendars
  move a series, and given its new length where the edit changed it. Left as it
  is when either has no timing.
  """
  @spec moved(entry, map(), map()) :: entry
        when entry: %{
               required(:start) => Date.t() | DateTime.t(),
               required(:end) => Date.t() | DateTime.t(),
               optional(atom()) => term()
             }
  def moved(entry, original, updated) do
    with {:ok, moved_by} <- moved_by(original, updated),
         {:ok, duration} <- duration(updated) do
      start = move(entry.start, moved_by)

      kept =
        if duration(original) == {:ok, duration},
          do: between(entry.start, entry.end),
          else: duration

      %{entry | start: start, end: lasting(start, kept)}
    else
      _untimed -> entry
    end
  end

  @doc """
  `row`, a cached occurrence of the series `original` belongs to, as an edit of
  every occurrence leaves it: `changes` is what it gave `original`, whose timing
  moves `row` as far as it moved `original` (`moved/3`).
  """
  @spec edited(map(), map(), map()) :: map()
  def edited(%{id: id} = row, %{id: id}, changes), do: Map.merge(row, changes)

  def edited(row, original, changes) do
    row
    |> Map.merge(Map.drop(changes, [:start_at, :end_at, :start_date, :end_date]))
    |> Map.merge(moved_timing(timing(row), original, Map.merge(original, changes)))
  end

  defp moved_timing(%{start: _start} = timing, original, updated) do
    case moved(timing, original, updated) do
      %{start: %Date{} = from, end: to} -> %{start_date: from, end_date: to}
      %{start: from, end: to} -> %{start_at: from, end_at: to}
    end
  end

  defp moved_timing(_untimed, _original, _updated), do: %{}

  @doc """
  `event`'s timing as an entry gives it: its dates (end exclusive) when all
  day, its instants otherwise, and nothing when it has neither.
  """
  @spec timing(map()) :: %{
          optional(:start) => Date.t() | DateTime.t(),
          optional(:end) => Date.t() | DateTime.t()
        }
  def timing(%{all_day: true, start_date: %Date{} = from, end_date: %Date{} = to}),
    do: %{start: from, end: to}

  def timing(event) do
    case {start_at(event), Map.get(event, :end_at) || Map.get(event, :end_time)} do
      {%DateTime{} = from, %DateTime{} = to} -> %{start: from, end: to}
      _untimed -> %{}
    end
  end

  @doc """
  `entries` as an email job's JSON arg, each with its `:sequence` when set,
  and its `:held_by` when known.
  """
  @spec to_arg([entry()]) :: [%{String.t() => String.t() | non_neg_integer() | [String.t()]}]
  def to_arg(entries) do
    Enum.map(entries, fn entry ->
      %{"uid" => entry.uid, "start" => encode(entry.start), "end" => encode(entry.end)}
      |> put_known("sequence", Map.get(entry, :sequence))
      |> put_known("held_by", Map.get(entry, :held_by))
    end)
  end

  @doc "Those of `entries` the guest at `address`, as the event spells it, may hold."
  @spec held_by([entry()], String.t()) :: [entry()]
  def held_by(entries, address) do
    address = Recipients.email(%{email: address})

    Enum.filter(entries, fn entry ->
      holders = Map.get(entry, :held_by)
      is_nil(holders) or address in holders
    end)
  end

  @doc """
  Whether every guest of `event` holds its entry when no record of the entry
  says otherwise: it is the invitation's, or the row has a notified state or
  revision, so an email about it went to them all.
  """
  @spec sent_to_all?(map()) :: boolean()
  def sent_to_all?(event) do
    row = row(event)

    case first_occurrence(row) do
      {:first, _series_uid, _first} -> true
      {:other, _series_uid, _first} -> emailed?(row)
      :none -> Map.get(row, :recurring_event_id) in [nil, ""] or emailed?(row)
    end
  end

  @doc """
  The entries an email job's arg names, leaving out any unreadable. An entry
  of a job queued before entries carried their own SEQUENCE has a nil
  `:sequence`, and is sent at the email's.
  """
  @spec from_arg(term()) :: [entry()]
  def from_arg(arg) when is_list(arg) do
    Enum.flat_map(arg, fn
      %{"uid" => uid, "start" => start, "end" => ending} = entry when is_binary(uid) ->
        with %{} = start <- decode(start),
             %{} = ending <- decode(ending),
             do: [
               %{
                 uid: uid,
                 start: start,
                 end: ending,
                 sequence: sequence_arg(entry),
                 held_by: entry["held_by"]
               }
             ],
             else: (_unreadable -> [])

      _unreadable ->
        []
    end)
  end

  def from_arg(_none), do: []

  defp put_known(arg, _key, nil), do: arg
  defp put_known(arg, key, value), do: Map.put(arg, key, value)

  defp sequence_arg(%{"sequence" => sequence}) when is_integer(sequence) and sequence >= 0,
    do: sequence

  defp sequence_arg(_legacy), do: nil

  defp encode(%Date{} = date), do: Date.to_iso8601(date)
  defp encode(%DateTime{} = at), do: DateTime.to_iso8601(at)

  defp decode(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} ->
        at

      {:error, _not_an_instant} ->
        case Date.from_iso8601(value) do
          {:ok, date} -> date
          {:error, _unreadable} -> nil
        end
    end
  end

  defp decode(_value), do: nil

  # The entries besides `own_uid`'s, once each: the first listed keeps its
  # timing, and the highest revision any of them was sent at is kept, since
  # the guest holds that one, with the guests the record says hold it, and the
  # UID it is filed under where any of them knows another than its own.
  defp others(entries, own_uid) do
    kept = Enum.reject(entries, &(is_nil(&1) or &1.uid == own_uid))
    by_uid = Enum.group_by(kept, & &1.uid)

    kept
    |> Enum.uniq_by(& &1.uid)
    |> Enum.map(fn %{uid: uid} = entry ->
      same = Map.fetch!(by_uid, uid)
      sequences = same |> Enum.map(&Map.get(&1, :sent_sequence)) |> Enum.reject(&is_nil/1)

      Map.merge(entry, %{
        sent_sequence: Enum.max(sequences, fn -> nil end),
        held_by: Enum.find_value(same, &Map.get(&1, :held_by)),
        filed_uid: Enum.find(Enum.map(same, & &1.filed_uid), uid, &(&1 != uid))
      })
    end)
  end

  defp emailed_occurrences(row, recorded) do
    row
    |> series_rows()
    |> Enum.filter(&emailed?/1)
    |> Enum.flat_map(&own_entry(&1, recorded))
  end

  # The occurrences the guests hold an entry of their own of, as they are cached.
  # One known from the record alone counts once the calendar has its last change.
  defp cached_occurrences(row, []), do: emailed_occurrences(row, [])

  defp cached_occurrences(row, recorded) do
    filed = MapSet.new(recorded, & &1.filed_uid)
    # Read once for all of them: it is the same series.
    outlook_uid = if to_string(Map.get(row, :provider)) == "outlook", do: series_uid(row)

    row
    |> series_rows()
    |> Enum.filter(fn occurrence ->
      emailed?(occurrence) or
        (occurrence.sync_state == "synced" and
           (occurrence.uid in filed or
              (is_binary(outlook_uid) and slot_uid(outlook_uid, occurrence) in filed)))
    end)
    |> Enum.flat_map(&own_entry(&1, recorded))
  end

  # The SEQUENCE last sent for the invitation's entry, which the series'
  # first occurrence's row records when an email about it went out on its
  # own; nil once the series' rows are gone. The series' own row can share
  # the first start, so the highest of the rows there is taken.
  defp first_sent_sequence(row, first) do
    row
    |> series_rows()
    |> Enum.filter(&same_start?(SeriesStart.slot_of_cached(&1), first))
    |> Enum.map(&(&1.ical_sequence || 0))
    |> Enum.max(fn -> nil end)
  end

  defp series_rows(row) do
    with integration_id when is_integer(integration_id) <-
           Map.get(row, :calendar_integration_id),
         {:ok, address} <- Occurrence.series_address(row) do
      ProviderCalendarSeriesQueries.list_rows(integration_id, address)
    else
      _no_series -> []
    end
  end

  defp emailed?(row),
    do:
      not LastNotifiedState.empty?(Map.get(row, :last_notified_state) || %{}) or
        (Map.get(row, :ical_sequence) || 0) > 0

  @doc """
  The entry of the cached row `row` itself, in a list, among the entries
  `recorded` for its series; none for a row without a timing.
  """
  @spec own_entry(map(), [entry()]) :: [entry()]
  def own_entry(row, recorded) do
    case timing(row) do
      %{start: _start, end: _end} = timing ->
        [
          Map.merge(timing, %{
            uid: held_uid(row, recorded),
            filed_uid: filed_uid(row),
            sent_sequence: Map.get(row, :ical_sequence)
          })
        ]

      _untimed ->
        []
    end
  end

  defp row(%ProviderCalendarEventSchema{} = row), do: row
  defp row(event), do: Occurrence.cached_row(event)

  # Whether `row` is the first occurrence of a series whose UID is known
  # (`{:first, uid, first_start}`) or another one of it (`{:other, ...}`).
  defp first_occurrence(row) do
    with series_uid when is_binary(series_uid) <- series_uid(row),
         %{} = first <- SeriesStart.of_cached(row),
         %{} = slot <- SeriesStart.slot_of_cached(row) do
      if same_start?(slot, first),
        do: {:first, series_uid, first},
        else: {:other, series_uid, first}
    else
      _not_an_occurrence -> :none
    end
  end

  defp same_start?(%DateTime{} = a, %DateTime{} = b), do: DateTime.compare(a, b) == :eq
  defp same_start?(%Date{} = a, %Date{} = b), do: Date.compare(a, b) == :eq
  defp same_start?(_a, _b), do: false

  @doc """
  The UID of the series the cached occurrence `row` belongs to (see the
  moduledoc), or nil when it is not known. Only an occurrence names a series
  apart from itself: a single event or a master's own row is filed under its
  own UID, and answers nil.
  """
  @spec series_uid(map()) :: String.t() | nil
  def series_uid(row) do
    case to_string(Map.get(row, :provider)) do
      "google" -> google_series_uid(row)
      "outlook" -> outlook_series_uid(row)
      _caldav_or_other -> caldav_series_uid(row)
    end
  end

  defp google_series_uid(%{recurring_event_id: master_id} = row)
       when is_binary(master_id) and master_id != "" do
    MapKeys.get_binary(Map.get(row, :provider_metadata), :iCalUID) || unstamped(row.uid)
  end

  defp google_series_uid(_row), do: nil

  defp unstamped(uid) when is_binary(uid) do
    case Regex.run(@google_stamp, uid, capture: :all_but_first) do
      [series_uid] when is_binary(series_uid) -> series_uid
      _unstamped -> nil
    end
  end

  defp unstamped(_uid), do: nil

  defp outlook_series_uid(%{recurring_event_id: master_id, calendar_integration_id: id})
       when is_binary(master_id) and master_id != "" and is_integer(id),
       do: SeriesRules.ical_uid(id, master_id)

  defp outlook_series_uid(_row), do: nil

  # An expanded occurrence is filed under the resource's UID and its key; the
  # resource's own row keeps the bare UID.
  defp caldav_series_uid(row) do
    with :caldav <- Occurrence.series_family(row),
         {:ok, _key} <- Occurrence.occurrence_key(row) do
      MapKeys.get_binary(Map.get(row, :provider_metadata), :uid)
    else
      _not_an_occurrence -> nil
    end
  end

  # How far an edit moved `from`, in seconds on the wall clock of its series'
  # zone, with that zone: the instants lie another distance apart when the move
  # crosses a change of the clocks. An all-day series moves by whole days.
  defp moved_by(%{all_day: true, start_date: %Date{} = from} = event, %{start_date: %Date{} = to}),
       do: {:ok, {Date.diff(to, from) * @day, Map.get(event, :timezone)}}

  defp moved_by(from, to) do
    zone = Map.get(from, :timezone)

    with %DateTime{} = from_at <- start_at(from),
         %DateTime{} = to_at <- start_at(to) do
      {:ok, {NaiveDateTime.diff(wall(to_at, zone), wall(from_at, zone)), zone}}
    else
      _untimed -> :error
    end
  end

  defp wall(at, zone) do
    {local, _zone} = DateTimeUtils.shift_or_utc(at, zone)
    DateTime.to_naive(local)
  end

  defp duration(%{all_day: true, start_date: %Date{} = from, end_date: %Date{} = to}),
    do: {:ok, between(from, to)}

  defp duration(event) do
    with %DateTime{} = from <- start_at(event),
         %DateTime{} = to <- Map.get(event, :end_at) || Map.get(event, :end_time) do
      {:ok, between(from, to)}
    else
      _untimed -> :error
    end
  end

  defp between(%Date{} = from, %Date{} = to), do: {:days, Date.diff(to, from)}
  defp between(%DateTime{} = from, %DateTime{} = to), do: {:seconds, DateTime.diff(to, from)}

  defp start_at(event), do: Map.get(event, :start_at) || Map.get(event, :start_time)

  # Not moved at all, a start keeps its instant, which its reading on the wall
  # clock does not tell in the hour the clocks repeat.
  defp move(start, {0, _zone}), do: start
  defp move(%Date{} = date, {seconds, _zone}), do: Date.add(date, div(seconds, @day))

  defp move(%DateTime{} = at, {seconds, zone}) do
    {local, zone} = DateTimeUtils.shift_or_utc(at, zone)
    moved = local |> DateTime.to_naive() |> NaiveDateTime.add(seconds)

    moved
    |> NaiveDateTime.to_date()
    |> DateTimeUtils.create_datetime_safe(NaiveDateTime.to_time(moved), zone)
    |> DateTime.shift_zone!("Etc/UTC")
  end

  # The first start takes the series' type, which an edit between a timed
  # and an all-day series no longer matches; such an entry lasts the whole days
  # or seconds the other type gives.
  defp lasting(%Date{} = date, {:days, days}), do: Date.add(date, days)
  defp lasting(%Date{} = date, {:seconds, seconds}), do: Date.add(date, div(seconds, @day))
  defp lasting(%DateTime{} = at, {:seconds, seconds}), do: DateTime.add(at, seconds)
  defp lasting(%DateTime{} = at, {:days, days}), do: DateTime.add(at, days * @day)
end
