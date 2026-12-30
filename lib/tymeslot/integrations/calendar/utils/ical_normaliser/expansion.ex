defmodule Tymeslot.Integrations.Calendar.ICalNormaliser.Expansion do
  # Room for 130 daily or 900 weekly series without an end in a subscribed
  # feed, whose series are expanded furthest ahead (`Sync.booking_window/1`).
  @max_occurrences 150_000

  # Room for four CalDAV series of every working day with 200 occurrences edited
  # one by one each, whose documents of 640 KB every occurrence is stored with,
  # or nine with 100.
  @max_stored_bytes 2_000_000_000

  # Room for 300 series of every working day that began ten years ago and end by a
  # `COUNT`. Following as many starts as this takes about as long as reading a
  # calendar of `@max_occurrences`: some ten seconds.
  @max_stepping_cost 1_000_000

  # A date as it is stored, in a row's exceptions and in its metadata.
  @stored_date_bytes 25

  @moduledoc """
  Recurrence expansion for `Tymeslot.Integrations.Calendar.ICalNormaliser`:
  turns a batch as `Tymeslot.Integrations.Calendar.ICalParser` emits it into
  one map per occurrence within a range, with each series expanded in its own
  zone and the occurrences its overrides replace left out.

  ## Marker contract

  `expand_all/3` adds these keys to the raw maps it returns, and
  `ICalNormaliser` reads them when it builds a `CalendarEvent`:

    * `_recurring`: `true` on an occurrence generated from a series
      (`series?/1`), by its RRULE or its RDATEs. Only such a map carries
      `_occ_start` and `_occ_end`.
    * `_occ_start`, `_occ_end`: the occurrence's own start and end, in the
      event's zone when timed, which replace the master's DTSTART/DTEND.
    * `_uid_suffix`: the occurrence's stamp, appended to the master's UID as
      `<uid>_<suffix>` to give each occurrence its own cache identity. Set on
      every generated occurrence and on every override (keyed by the slot its
      `RECURRENCE-ID` names); absent on a one-off event, which keeps its UID.
    * `_former_suffixes`: the other stamps an occurrence may be cached under,
      by which it takes its row over: those of a series in a zone that only its
      calendar knows (`ICalNormaliser.OwnClock.former_keys/3`), that of a date of
      a series that starts at a time the clocks skip, and that of an
      override's `RECURRENCE-ID` as written (`occurrence_key/2`), where the slot
      it names has another. Absent where there is none.

  The markers are internal, and nothing that is stored or handed on carries
  them.

  ## Budget

  A series is a few lines however often it repeats, and every occurrence of it
  is an event of its own to hold and to store. A small calendar can so be
  written to grow to any size, or to be followed for hours without coming to
  anything, and one batch is bounded in each:

    * its series may come to #{@max_occurrences} occurrences. The occurrences of
      a series share all it says in memory, so each takes about the same;
    * its events may come to #{div(@max_stored_bytes, 1_000_000_000)} GB once stored. Every row is stored with
      all its event says, and with the whole document of its CalDAV resource;
    * its rules may take as long to follow as #{@max_stepping_cost} starts do, those before
      the range included (`Recurrence.SteppingCost`). That is worked out before
      any is followed.

  A batch past any of these is refused whole as `:response_too_large`, at the
  latest at the series that crosses it, before the rest are expanded: a shortened
  one would leave busy hours open for booking.
  """

  alias Tymeslot.Integrations.Calendar.ICalNormaliser.OwnClock
  alias Tymeslot.Integrations.Calendar.ICalParser
  alias Tymeslot.Integrations.Calendar.Recurrence.SteppingCost
  alias Tymeslot.Integrations.Calendar.RecurrenceExpander
  alias Tymeslot.Utils.DateTimeUtils
  alias Tymeslot.Utils.DateTimeUtils.ICal

  @expansion_keys [:_occ_start, :_occ_end, :_recurring, :_uid_suffix, :_former_suffixes]

  @doc """
  Expands `raw_events`, a batch as `ICalParser` emits it, into the events that
  occupy time within `[range_start, range_end]`, without building
  `CalendarEvent` structs: the shape the live busy-time check reads.

  A series is expanded exactly as `ICalNormaliser.normalise_events/3` expands
  it, in its own zone and with the occurrences its overrides replace left out,
  so the live check and the cache agree on when a recurring event takes place.
  Each occurrence keeps the master's fields with `start_time` and `end_time`
  set to its own times (in UTC when timed); overrides and one-off events pass
  through as they are, but for a date a timed one ends on (`timed_end/2`). A batch over the budget is refused as by
  `expand_all/3`.
  """
  @spec expand_occurrences([map()], DateTime.t(), DateTime.t()) ::
          {:ok, [map()]} | {:error, :response_too_large}
  def expand_occurrences(raw_events, range_start, range_end) do
    with {:ok, events} <- expand_all(raw_events, range_start, range_end),
         do: {:ok, Enum.map(events, &with_occurrence_times/1)}
  end

  defp with_occurrence_times(%{_recurring: true} = raw) do
    raw
    |> Map.merge(%{start_time: in_utc(raw._occ_start), end_time: in_utc(raw._occ_end)})
    |> Map.drop([:vtimezone, :nominal_length, :written_start | @expansion_keys])
  end

  defp with_occurrence_times(%{start_time: %DateTime{}, end_time: %Date{} = date} = raw),
    do: with_occurrence_times(%{raw | end_time: in_utc(timed_end(raw, date))})

  defp with_occurrence_times(raw),
    do: Map.drop(raw, [:vtimezone, :nominal_length, :written_start | @expansion_keys])

  defp in_utc(%DateTime{} = datetime), do: DateTime.shift_zone!(datetime, "Etc/UTC")
  defp in_utc(value), do: value

  @doc """
  The one expansion of parser output, shared by
  `ICalNormaliser.normalise_events/3` and `expand_occurrences/3`: overrides are
  indexed against the whole batch before any master is expanded.

  Returns the raw maps with the markers described in the moduledoc added: each
  generated occurrence of a series carries `_recurring`, `_occ_start`,
  `_occ_end` and `_uid_suffix`; an override carries `_uid_suffix` only; a
  one-off event passes through unmarked.

  Answers `{:error, :response_too_large}` for a batch over the budget (see the
  moduledoc).
  """
  @spec expand_all([map()], DateTime.t(), DateTime.t()) ::
          {:ok, [map()]} | {:error, :response_too_large}
  def expand_all(raw_events, range_start, range_end) do
    with {:ok, expanded} <- expand_each(raw_events, range_start, range_end),
         do: {:ok, for({raw, marks} <- expanded, mark <- marks, do: Map.merge(raw, mark))}
  end

  @doc """
  As `expand_all/3`, with the occurrences of each event kept beside it: the
  raw map once, and for each of its occurrences the markers to merge into it.
  For a reader that works out what the occurrences have in common only once.
  """
  @spec expand_each([map()], DateTime.t(), DateTime.t()) ::
          {:ok, [{map(), [map()]}]} | {:error, :response_too_large}
  def expand_each(raw_events, range_start, range_end) do
    raw_events = Enum.map(raw_events, &settle_date_end/1)

    if stepping_cost(raw_events, range_start, range_end) > @max_stepping_cost do
      {:error, :response_too_large}
    else
      series = index_series(raw_events)
      overrides = index_overrides(raw_events, series)

      within_budget(raw_events, &expand_event(&1, range_start, range_end, overrides, series))
    end
  end

  # An event that ends on a date before it starts is given the parser's default
  # length, as one that ends at a time before it is (`ICalParser.settle_end/1`).
  # Whether it does shows only once the date is midnight on the event's clock.
  defp settle_date_end(raw) do
    case settled_date_end(raw) do
      %{duration_defaulted: true, end_time: ends} ->
        raw
        |> Map.merge(%{end_time: ends, duration_defaulted: true})
        |> Map.replace(:dtend, ends)

      _ends_later ->
        raw
    end
  end

  @doc """
  `raw` with the time it ends at in place of a date a timed event ends on, the
  one `expand_all/3` gives it; any other event as it is. For comparing how long
  events run before they are expanded.
  """
  @spec with_timed_end(map()) :: map()
  def with_timed_end(raw) when is_map(raw) do
    case settled_date_end(raw) do
      %{end_time: ends} -> Map.put(raw, :end_time, ends)
      nil -> raw
    end
  end

  defp settled_date_end(raw) do
    case times(raw) do
      %{start_time: %DateTime{} = starts, end_time: %Date{} = date} ->
        ICalParser.settle_end(%{start_time: starts, end_time: timed_end(raw, date)})

      _no_date_end ->
        nil
    end
  end

  defp stepping_cost(raw_events, range_start, range_end) do
    Enum.sum_by(raw_events, fn raw ->
      if series?(raw) and rule(raw) != nil,
        do: SteppingCost.starts(rule(raw), times(raw), range_start, range_end),
        else: 0
    end)
  end

  defp times(raw),
    do: %{start_time: raw[:start_time], end_time: raw[:end_time]}

  defp within_budget(raw_events, expand) do
    expanded =
      Enum.reduce_while(
        raw_events,
        {[], @max_occurrences, @max_stored_bytes},
        fn raw, {expanded, occurrences_left, bytes_left} ->
          marks = expand.(raw)
          occurrences_left = occurrences_left - Enum.count(marks, &is_map_key(&1, :_recurring))
          bytes_left = bytes_left - length(marks) * stored_bytes(raw)

          if occurrences_left < 0 or bytes_left < 0,
            do: {:halt, :over_budget},
            else: {:cont, {[{raw, marks} | expanded], occurrences_left, bytes_left}}
        end
      )

    case expanded do
      :over_budget -> {:error, :response_too_large}
      {events, _occurrences_left, _bytes_left} -> {:ok, Enum.reverse(events)}
    end
  end

  # About what one row of `raw` takes: what the event says, in the row's columns
  # and again in its metadata, and the document it came in.
  defp stored_bytes(raw) do
    {document, said} = raw |> Map.delete(:vtimezone) |> Map.pop(:raw_ical)
    {dates, said} = Map.split(said, [:exdates, :rdates])
    dates = dates |> Map.values() |> Enum.sum_by(&length(List.wrap(&1)))

    byte_size(document || "") +
      2 * (:erlang.external_size(said) + dates * @stored_date_bytes)
  end

  # A recurring event's CalDAV resource holds the master VEVENT plus one VEVENT
  # per occurrence that has been edited on its own, each carrying a
  # `RECURRENCE-ID` and no `RRULE`. They share the master's UID by RFC 5545, so
  # the pair `{uid, occurrence}` is what tells them apart. Indexed here once so
  # that expanding a master can skip the slots its overrides take over, rather
  # than generating an occurrence at the original time beside the edited one.
  defp index_overrides(raw_events, series) do
    for raw <- raw_events,
        override?(raw),
        key = override_key(raw, series),
        is_binary(key),
        into: MapSet.new(),
        do: {raw[:uid], key}
  end

  @doc """
  Whether `raw` is an override: a VEVENT carrying a `RECURRENCE-ID`, whatever
  else it carries.

  An override is never expanded: even one written with `RANGE=THISANDFUTURE`,
  which replaces its occurrence and every later one, is applied to its own slot
  only: the wider reading needs the master's rule truncated as well and is not
  attempted here. `ICalNormaliser.normalise_events/3` reports it as a series
  read only in part.
  """
  @spec override?(map()) :: boolean()
  def override?(raw), do: is_binary(raw[:recurrence_id]) and raw[:recurrence_id] != ""

  @doc """
  Whether `raw` is a series: a VEVENT that repeats by a rule (`RRULE`) or on
  dates it lists (`RDATE`), and is no override of one.
  """
  @spec series?(map()) :: boolean()
  def series?(raw),
    do: not override?(raw) and (rule(raw) != nil or raw[:rdates] not in [nil, []])

  defp rule(raw) do
    rrule = raw[:recurrence_rule]
    if is_binary(rrule) and rrule != "", do: rrule
  end

  # How the slots of each series are named, by its UID.
  defp index_series(raw_events) do
    for raw <- raw_events,
        series?(raw),
        into: %{},
        do: {raw[:uid], OwnClock.of(raw) || slots(raw)}
  end

  defp slots(raw) do
    form =
      cond do
        is_struct(raw[:start_time], Date) -> :dates
        raw[:floating] -> :as_written
        true -> :in_zone
      end

    first = in_event_zone(raw[:start_time], raw[:timezone])

    case skipped_start(start_slot(raw, first), first) do
      nil -> {form, raw[:timezone]}
      skipped -> {{:skipped_start, form, skipped}, raw[:timezone]}
    end
  end

  # The override's own DTSTART zone is used only when the resource carries no
  # master; another client may have written the override's timing in UTC or in
  # any other zone.
  defp slots_of(raw, series), do: Map.get(series, raw[:uid], {:as_written, raw[:timezone]})

  defp override_key(raw, series) do
    case slots_of(raw, series) do
      %OwnClock{} = clock -> OwnClock.override_key(clock, raw) || written_key(raw)
      slots -> slot_key(raw[:recurrence_id], raw[:recurrence_id_at], slots)
    end
  end

  defp written_key(raw), do: occurrence_key(raw[:recurrence_id], raw[:timezone])

  # The markers of each occurrence of `raw` in the range.
  defp expand_event(raw, range_start, range_end, overrides, series) do
    cond do
      override?(raw) ->
        # The override replaces the occurrence its `RECURRENCE-ID` names, so it
        # is identified by that slot and not by its own `DTSTART`: an override
        # that was itself rescheduled has a start that no longer matches the
        # occurrence it stands in for, and suffixing from it would file the row
        # beside that occurrence instead of over it. Its timing, summary and
        # the rest still come from its own properties.
        [
          put_former(
            %{_uid_suffix: override_key(raw, series) || own_suffix(raw)},
            former_override_suffixes(raw, series)
          )
        ]

      series?(raw) ->
        expand_series(raw, OwnClock.of(raw), range_start, range_end, overrides)

      true ->
        [%{}]
    end
  end

  defp former_override_suffixes(raw, series) do
    suffixes =
      case slots_of(raw, series) do
        %OwnClock{} = clock ->
          if key = written_key(raw),
            do: [key],
            else: former_start_suffixes(clock, raw[:start_time])

        {_form, timezone} ->
          List.wrap(occurrence_key(raw[:recurrence_id], timezone))
      end

    Enum.map(suffixes, &{&1, nil})
  end

  defp former_start_suffixes(clock, %DateTime{} = start),
    do: OwnClock.former_start_keys(clock, start)

  defp former_start_suffixes(_clock, start), do: [occurrence_suffix(start)]

  defp put_former(marks, suffixes) do
    case Enum.reject(suffixes, fn {suffix, _held} -> suffix == marks._uid_suffix end) do
      [] -> marks
      former -> Map.put(marks, :_former_suffixes, former)
    end
  end

  defp expand_series(raw, %OwnClock{} = clock, range_start, range_end, overrides) do
    for occurrence <- OwnClock.occurrences(clock, raw, range_start, range_end),
        suffix = OwnClock.key(clock, occurrence.wall),
        not MapSet.member?(overrides, {raw[:uid], suffix}) do
      put_former(
        %{
          _occ_start: occurrence.start,
          _occ_end: occurrence.finish,
          _recurring: true,
          _uid_suffix: suffix
        },
        OwnClock.former_keys(clock, raw, occurrence)
      )
    end
  end

  defp expand_series(raw, nil, range_start, range_end, overrides) do
    timezone = raw[:timezone]

    %{start_time: first, end_time: finish} = times(raw)
    first = in_event_zone(first, timezone)

    expander_event = %{
      start_time: first,
      end_time: raw |> end_like(finish, first) |> in_event_zone(timezone),
      nominal_length: raw[:nominal_length],
      start_slot: start_slot(raw, first),
      recurrence_rule: rule(raw)
    }

    skipped = skipped_start(expander_event.start_slot, first)
    exdates = excluded_starts(parse_exdates(raw[:exdates] || []), skipped, first)
    rdates = parse_exdates(raw[:rdates] || [])

    expander_event
    |> RecurrenceExpander.expand(range_start, range_end, exdates: exdates, rdates: rdates)
    |> Enum.map(&{&1, occurrence_suffix(&1.start_time)})
    |> Enum.reject(fn {_occurrence, suffix} ->
      MapSet.member?(overrides, {raw[:uid], suffix})
    end)
    |> Enum.map(fn {occurrence, suffix} ->
      put_former(
        %{
          _occ_start: occurrence.start_time,
          _occ_end: occurrence.end_time,
          _recurring: true,
          _uid_suffix: suffix
        },
        former_suffixes(occurrence.start_time, skipped)
      )
    end)
  end

  # A cache written by a version that repeated a series with a skipped start at
  # the time shown on its first date has its other dates filed under that time.
  defp former_suffixes(%DateTime{} = start, {shown, written}) do
    wall = DateTime.to_naive(start)

    if same_time?(wall, written),
      do: [{occurrence_suffix(move(wall, written, shown)), nil}],
      else: []
  end

  defp former_suffixes(_start, _not_skipped), do: []

  # Such a version also wrote the dates cancelled here at that time.
  defp excluded_starts(exdates, nil, _first), do: exdates

  defp excluded_starts(exdates, skipped, first) do
    Enum.map(exdates, fn
      %DateTime{} = at ->
        wall = at |> DateTime.shift_zone!(first.time_zone) |> DateTime.to_naive()
        wall |> repeated_at(skipped, first.time_zone) |> placed(first.time_zone)

      date ->
        date
    end)
  end

  @typedoc """
  The first start of a series that begins at a time the clocks skip: the wall
  clock it is shown at, and the one written, which it repeats at.
  """
  @type skipped_start :: {shown :: NaiveDateTime.t(), written :: NaiveDateTime.t()}

  @doc """
  The `t:skipped_start/0` of a series written to start at the wall clock
  `written` and first shown at `first`, or `nil` when they are the same.
  """
  @spec skipped_start(NaiveDateTime.t() | nil, term()) :: skipped_start() | nil
  def skipped_start(%NaiveDateTime{} = written, %DateTime{} = first) do
    shown = DateTime.to_naive(first)
    if NaiveDateTime.compare(shown, written) != :eq, do: {shown, written}
  end

  def skipped_start(_written, _first), do: nil

  @doc """
  The slot meant by the wall clock `wall` in `timezone`, which may name it by the
  time the series is shown at on its first date. It is right as it is on another
  date the clocks skip the slot, where the series does show at that time.
  """
  @spec repeated_at(NaiveDateTime.t(), skipped_start(), String.t() | nil) :: NaiveDateTime.t()
  def repeated_at(wall, {shown, written}, timezone) do
    slot = move(wall, shown, written)

    if same_time?(wall, shown) and
         DateTime.compare(placed(slot, timezone), placed(wall, timezone)) != :eq,
       do: slot,
       else: wall
  end

  defp move(wall, from, to), do: NaiveDateTime.add(wall, NaiveDateTime.diff(to, from))

  defp same_time?(one, other),
    do: Time.compare(NaiveDateTime.to_time(one), NaiveDateTime.to_time(other)) == :eq

  defp placed(wall, timezone) do
    DateTimeUtils.create_datetime_safe(
      NaiveDateTime.to_date(wall),
      NaiveDateTime.to_time(wall),
      timezone || "Etc/UTC"
    )
  end

  # DTSTART as written, while it names `first` on the clock the series is
  # expanded on; one written in UTC or placed on another clock does not.
  defp start_slot(%{written_start: %NaiveDateTime{} = slot}, %DateTime{} = first) do
    {date, time} = {NaiveDateTime.to_date(slot), NaiveDateTime.to_time(slot)}

    with {:ok, at} <- DateTimeUtils.resolve_local(date, time, first.time_zone),
         :eq <- DateTime.compare(at, first) do
      slot
    else
      _another_time -> nil
    end
  end

  defp start_slot(_raw, _first), do: nil

  defp end_like(raw, finish, %DateTime{}), do: timed_end(raw, finish)
  defp end_like(_raw, finish, _all_day), do: finish

  @doc """
  `finish` as the end of `raw`, an event that starts at a time: a `Date` is
  midnight on the event's own clock, and anything else is returned as it is.

  A DATE-valued DTEND carries no zone. Reading it as UTC would end the event
  early anywhere west of Greenwich, freeing time the owner is still busy.
  """
  @spec timed_end(map(), term()) :: term()
  def timed_end(raw, %Date{} = date) do
    case OwnClock.of(raw) do
      nil -> midnight(date, in_event_zone(times(raw).start_time, raw[:timezone]).time_zone)
      clock -> OwnClock.midnight(clock, date)
    end
  end

  def timed_end(_raw, finish), do: finish

  @doc """
  Midnight at the start of `date` in `timezone`, in UTC when no time zone
  database knows it. A DST transition can leave that midnight ambiguous or
  missing; both take the later instant, which keeps the longer of the two
  readings of an event's end blocked.
  """
  @spec midnight(Date.t(), String.t()) :: DateTime.t()
  def midnight(date, timezone) do
    case DateTime.new(date, ~T[00:00:00], timezone) do
      {:ok, midnight} -> midnight
      {:ambiguous, _first, second} -> second
      {:gap, _just_before, just_after} -> just_after
      {:error, _reason} -> DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
    end
  end

  @doc """
  The key a date an event lists (`RDATE`) is filed under, in the event's
  `timezone`: what its occurrence's uid is suffixed with.
  """
  @spec listed_key(Date.t() | DateTime.t(), String.t() | nil) :: String.t()
  def listed_key(date, timezone), do: date |> in_event_zone(timezone) |> occurrence_suffix()

  @occurrence_uid ~r/\A(.+)_\d{8}(?:T\d{6})?\z/s

  @doc """
  The UID of the event an occurrence cached under `uid` belongs to; `nil` for a
  uid that ends in no occurrence's key.
  """
  @spec series_uid(String.t()) :: String.t() | nil
  def series_uid(uid) do
    case Regex.run(@occurrence_uid, uid) do
      [_all, series_uid] when is_binary(series_uid) -> series_uid
      nil -> nil
    end
  end

  defp own_suffix(raw), do: occurrence_suffix(raw[:start_time])

  defp parse_exdates(exdates) when is_list(exdates), do: exdates
  defp parse_exdates(_other), do: []

  @doc """
  Puts `value` back in the event's own `timezone` when it is a `DateTime` and
  the zone resolves; returns it unchanged otherwise.
  """
  @spec in_event_zone(term(), String.t() | nil) :: term()
  # `ICalParser` resolves DTSTART/DTEND to UTC and carries the TZID alongside,
  # so a recurring event would otherwise reach `RecurrenceExpander` as a bare
  # UTC instant. The expander advances each occurrence in the wall clock of
  # whatever zone its DateTime carries (see `shift_calendar_days/2` there), so a
  # UTC one keeps the master's original offset for the whole series: a weekly
  # event created in winter still lands an hour late once the clocks go forward.
  # Restoring the event's own zone first is what lets the expander re-resolve
  # the correct offset per occurrence. Falls back to the value as-is when there
  # is no zone to restore or it cannot be resolved, matching the expander's own
  # never-lose-an-occurrence policy.
  def in_event_zone(%DateTime{} = datetime, timezone) when is_binary(timezone) do
    case DateTime.shift_zone(datetime, timezone) do
      {:ok, shifted} -> shifted
      {:error, _reason} -> datetime
    end
  end

  def in_event_zone(value, _timezone), do: value

  # Local wall-clock time, deliberately not UTC (`OwnClock.key/2` says what it is
  # in a zone only the calendar knows). `_occ_start` has already been
  # shifted into the event's own zone, so a `Z` here would label a local time as
  # UTC. The wall clock is also the more stable of the two: it does not move
  # across a DST transition, so an occurrence keeps one identity all year and
  # the cache updates its row instead of growing a second one. Rows are keyed on
  # `(calendar_integration_id, uid)`, so changing this format changes identity
  # for every occurrence already cached and needs a migration to rewrite them,
  # in the `provider_uid` of `event_colour_overrides` and
  # `event_bookability_overrides` as well as in the cache itself.
  # `20260904094944_strip_utc_label_from_occurrence_uids` is the pattern to
  # follow.
  defp occurrence_suffix(%Date{} = date), do: Calendar.strftime(date, "%Y%m%d")
  defp occurrence_suffix(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y%m%dT%H%M%S")
  defp occurrence_suffix(%NaiveDateTime{} = wall), do: Calendar.strftime(wall, "%Y%m%dT%H%M%S")
  defp occurrence_suffix(_other), do: "unknown"

  # The UTC marker's group always takes part in a timed match, so a value
  # without one captures it as "" rather than leaving it out.
  @recurrence_id ~r/^(\d{4})(\d{2})(\d{2})(?:T(\d{2})(\d{2})(\d{2})(Z?))?$/

  @doc """
  Reduces a raw `RECURRENCE-ID` value to the key the cache files the
  occurrence it names under: the wall-clock stamp in the series' own zone,
  `YYYYMMDDTHHMMSS` for a timed series or `YYYYMMDD` for an all-day one, the
  same stamp an expanded occurrence's uid is suffixed with.

  The value arrives as written on the wire: `20260501T100000` when its `TZID`
  parameter named a zone (the event's own) and taken as written, likewise
  `20260501` for an all-day series, and `20260501T080000Z` for a UTC instant,
  which is shifted into `timezone` (the series' IANA zone, or `nil` to keep it
  in UTC). A reader that knows the series, and so whether the value is in its
  form, asks `slot_key/3`.

  Returns `nil` for a value it cannot read.
  """
  @spec occurrence_key(String.t() | nil, String.t() | nil) :: String.t() | nil
  def occurrence_key(value, timezone) when is_binary(value) do
    case Regex.run(@recurrence_id, String.trim(value)) do
      [_all, y, m, d] -> y <> m <> d
      [_all, y, m, d, hh, mm, ss, ""] -> "#{y}#{m}#{d}T#{hh}#{mm}#{ss}"
      [_all, y, m, d, hh, mm, ss, "Z"] -> utc_suffix_in_zone([y, m, d, hh, mm, ss], timezone)
      _unrecognised -> nil
    end
  end

  def occurrence_key(_value, _timezone), do: nil

  @typedoc """
  How the slots of a series are named, with its IANA zone (`nil` for UTC):

    * `:in_zone`: by the wall clock in that zone, whatever zone a
      `RECURRENCE-ID` is written in;
    * `:as_written`: by the wall clock written, whatever zone stands with it. So
      it is for a floating series, which names no zone that one could differ
      from, and for an override whose series is not there to say;
    * `:dates`: by the date alone, for an all-day series. One written with a time
      is the date written: the time is midnight in whatever zone the program
      that wrote it had in mind, and shifting it can land on the day before;
    * `{:skipped_start, form, start}`: as `form`, one of the first two, for a
      series that begins at a time the clocks skip. A slot named by the time shown
      on the first date is the one at the time written, on the same date.
  """
  @type slots ::
          {form() | {:skipped_start, form(), skipped_start()}, String.t() | nil}

  @type form :: :in_zone | :as_written | :dates

  @doc """
  The key (`occurrence_key/2`) of the slot of a series a `RECURRENCE-ID` names,
  from its raw `value` and, where its `TZID` says it, the instant `at`
  (`ICalParser.zoned_instant/2`).

  RFC 5545 §3.8.4.4 has it in the value type and zone of the master's DTSTART,
  but not every program writes it so. Every reader of a `RECURRENCE-ID` goes
  through this one rule, so an override lines up with the occurrence it
  replaces whichever form the server wrote.
  """
  @spec slot_key(String.t() | nil, DateTime.t() | nil, slots()) :: String.t() | nil
  def slot_key(value, _at, {:dates, _timezone}) do
    with <<date::binary-size(8), _time::binary>> <- occurrence_key(value, nil), do: date
  end

  def slot_key(value, at, {{:skipped_start, form, skipped}, timezone}) do
    with key when is_binary(key) <- slot_key(value, at, {form, timezone}),
         {:ok, %NaiveDateTime{} = wall} <- ICal.parse_ical_datetime(key) do
      wall |> repeated_at(skipped, timezone) |> occurrence_suffix()
    else
      nil -> nil
      _a_date -> slot_key(value, at, {form, timezone})
    end
  end

  def slot_key(_value, %DateTime{} = at, {:in_zone, timezone}), do: listed_key(at, timezone)
  def slot_key(value, _at, {_form, timezone}), do: occurrence_key(value, timezone)

  defp utc_suffix_in_zone([y, m, d, hh, mm, ss], timezone) do
    with {:ok, date} <- Date.new(to_int(y), to_int(m), to_int(d)),
         {:ok, time} <- Time.new(to_int(hh), to_int(mm), to_int(ss)),
         {:ok, utc} <- DateTime.new(date, time, "Etc/UTC"),
         {:ok, local} <- to_event_zone(utc, timezone) do
      occurrence_suffix(local)
    else
      _unresolvable -> nil
    end
  end

  defp to_event_zone(datetime, timezone) when is_binary(timezone) and timezone != "",
    do: DateTime.shift_zone(datetime, timezone)

  defp to_event_zone(datetime, _no_zone), do: {:ok, datetime}

  defp to_int(value), do: String.to_integer(value)
end
