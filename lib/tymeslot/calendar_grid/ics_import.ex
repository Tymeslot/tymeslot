defmodule Tymeslot.CalendarGrid.IcsImport do
  @moduledoc """
  Imports the events of an uploaded `.ics` file into one of the user's
  writable calendars.

  Importing is a copy, not a subscription: each VEVENT is written to the
  chosen calendar as a new event of its own, under a fresh UID, so it can be
  edited there like any other and a second import of the same file never
  overwrites the first. A feed that should stay in step with its publisher is
  the ICS subscription provider's job, not this one.

  The work is split up so the dashboard can show what a file holds before
  anything is written:

    * `plan/3` parses the file and turns it into the events to write,
    * `target/3` checks the calendar chosen is the user's and writable, and
    * `run/3` writes a plan to it.

  An imported event keeps its title, description, location, timing,
  recurrence and free/busy flag. A floating time (one with no zone) is read
  as a wall-clock time in the zone the file states for itself
  (`X-WR-TIMEZONE`), or else in the importing user's, and an event in a zone only
  the file knows is written in one with the same clock (`IcsImport.OwnZones`).
  Its organiser and
  attendees are dropped: an import must never send invitations on someone
  else's behalf, and the attendees of a meeting the user was invited to are not
  theirs to invite.

  A series' cancelled occurrences, and those moved by an override, are carried
  across as exclusions on the series, and each moved occurrence is written as
  an event of its own at its new time; a change to an occurrence and every
  later one splits the series there. The dates an event lists to repeat on are
  written as an event each (see `IcsImport.Series`). Outlook takes no
  exclusions when a series is created, so `run/3` reports how many series it
  wrote without them.
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.CalendarGrid.IcsImport.Cutoff
  alias Tymeslot.CalendarGrid.IcsImport.OwnZones
  alias Tymeslot.CalendarGrid.IcsImport.Series
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Events, as: CalendarEvents
  alias Tymeslot.Integrations.Calendar.ICalBuilder
  alias Tymeslot.Integrations.Calendar.ICalNormaliser.FloatingTimes
  alias Tymeslot.Integrations.Calendar.ICalParser
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Timezones
  alias Tymeslot.Utils.DateTimeUtils

  require Logger

  # A full export of a busy calendar runs to a few megabytes; the parser holds
  # the whole document in memory, so the cap is kept a little above that.
  @max_bytes 5_000_000
  # Every event is a provider write, made one after another so as not to trip
  # a provider's own rate limit; a thousand takes a few minutes.
  @max_events 1_000
  # A file with more events is still read, so it can be narrowed to those
  # from a date on (`IcsImport.Cutoff`). Past this many VEVENTs, about as many
  # as `@max_bytes` holds, it is refused unread.
  @max_file_events 20_000
  # The backstop for a file whose cost no other limit foresees. Well beyond the
  # half a minute a large file may wait for its turn to be parsed.
  @max_plan_ms :timer.minutes(2)
  # A timed event is never written without a zone: Google requires one on a
  # series, and a UTC instant is exactly what a zoneless time was read as.
  @utc "Etc/UTC"
  # Writing on would only fail the same way for every remaining event; an
  # open circuit breaker refuses every write until it recovers.
  @fatal_errors [:unauthorized, :not_found, :read_only, :circuit_open]
  # This many failures in a row means the provider itself is failing, not
  # the events: a stalled server would otherwise cost one timeout per event.
  @max_failures_in_a_row 5
  # The failed titles reported back are a sample for the user to recognise,
  # not a log.
  @failed_sample_size 5

  @type event_data :: %{
          required(:summary) => String.t(),
          required(:start_time) => DateTime.t() | Date.t(),
          required(:end_time) => DateTime.t() | Date.t(),
          required(:all_day) => boolean(),
          optional(atom()) => term()
        }

  @type plan :: %{
          events: [event_data()],
          series: non_neg_integer(),
          cancelled: non_neg_integer(),
          unreadable: non_neg_integer(),
          from: Date.t() | nil,
          left_out: non_neg_integer()
        }

  @type target :: %{
          user_id: pos_integer(),
          integration: CalendarIntegrationSchema.t(),
          calendar_id: String.t() | nil
        }

  @type plan_error ::
          :too_large
          | :busy
          | :invalid_file
          | :no_events
          | :unreadable_events
          | :too_many_events
          | {:too_many_events, Cutoff.overview()}

  @type import_error :: :already_running

  @type summary :: %{
          total: non_neg_integer(),
          created: non_neg_integer(),
          failed: non_neg_integer(),
          failed_titles: [String.t()],
          exclusions_dropped: non_neg_integer(),
          rules_refused: non_neg_integer(),
          month_end_refused: non_neg_integer(),
          series_refused: non_neg_integer(),
          halted: atom() | nil
        }

  @doc "The largest file `plan/3` accepts, in bytes."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc "The most events one import writes."
  @spec max_events() :: pos_integer()
  def max_events, do: @max_events

  @doc "The most events a file may hold to be read at all."
  @spec max_file_events() :: pos_integer()
  def max_file_events, do: @max_file_events

  @doc """
  Parses an `.ics` document into the events an import would write, reading
  any floating time as a wall-clock time in the zone the document states for
  itself, or else in `timezone`.

  Cancelled events are left out and counted under `:cancelled`, and events
  without a UID or a readable start, or in a time zone they cannot be written in,
  under `:unreadable`; `:series` counts the
  recurring ones among `:events`. A file whose events are all unreadable is
  `{:error, :unreadable_events}`.

  A plan holds at most `max_events/0` events. A file with more is
  `{:error, {:too_many_events, overview}}`, where the overview
  (`IcsImport.Cutoff.overview/3`) says how many events each suggested cutoff
  would keep; one with more than `max_file_events/0` is refused unread, as
  `{:error, :too_many_events}`.

  A file over `max_bytes/0` is `{:error, :too_large}`, and so is one whose
  repeat rules cost too much to follow (`IcsImport.Series.resolve/2`) or that
  takes longer than #{div(@max_plan_ms, 60_000)} minutes to plan.

  Options:

    * `:from` - a date: only the events still running from its start on, in
      `timezone`, are planned (see `IcsImport.Cutoff`), and the rest are
      counted under `:left_out`. The cap applies to the events kept.
  """
  @spec plan(binary(), String.t(), keyword()) :: {:ok, plan()} | {:error, plan_error()}
  def plan(content, timezone \\ @utc, opts \\ [])

  def plan(content, _timezone, _opts)
      when is_binary(content) and byte_size(content) > @max_bytes,
      do: {:error, :too_large}

  def plan(content, timezone, opts) when is_binary(content) do
    # Counted before parsing, which costs far more than the count: a file of
    # tens of thousands of events is refused without being read.
    if vevent_count(content) > @max_file_events do
      {:error, :too_many_events}
    else
      within_time_limit(fn -> build_plan(content, timezone, Keyword.get(opts, :from)) end)
    end
  end

  # The task is linked, so it stops with a caller that is itself stopped, as when
  # the organiser closes the import while the file is read.
  defp within_time_limit(plan) do
    task = Tasks.async(plan)

    case Task.yield(task, max_plan_ms()) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} ->
        result

      {:exit, reason} ->
        exit(reason)

      nil ->
        Logger.warning("Planning an .ics import stopped at its time limit")
        {:error, :too_large}
    end
  end

  defp max_plan_ms, do: AppEnv.get_env(:tymeslot, :ics_import_max_plan_ms, @max_plan_ms)

  defp build_plan(content, timezone, from) do
    zone = if Timezones.valid?(timezone), do: timezone, else: @utc

    with {:ok, raw_events, unreadable} <- parse(content),
         {raw_events, unplaced} = OwnZones.settle(raw_events, zone),
         raw_events =
           Enum.map(raw_events, &FloatingTimes.place(&1, FloatingTimes.stated_zone(&1, zone))),
         {cancelled, live} = Enum.split_with(raw_events, &cancelled?/1),
         {:ok, events} <- build_events(live, cancelled) do
      unreadable = unreadable + unplaced
      {kept, left_out} = Cutoff.narrow(events, from, zone)

      cond do
        raw_events == [] and unreadable > 0 ->
          {:error, :unreadable_events}

        kept == [] ->
          {:error, :no_events}

        length(kept) > @max_events ->
          {:error, {:too_many_events, Cutoff.overview(events, zone, @max_events)}}

        true ->
          {:ok,
           %{
             events: kept,
             series: count_series(kept),
             cancelled: length(cancelled),
             unreadable: unreadable,
             from: from,
             left_out: left_out
           }}
      end
    end
  end

  defp vevent_count(content),
    do: length(Regex.scan(~r/^BEGIN:VEVENT/im, content, return: :index))

  @doc """
  Resolves where an import is written: `calendar_id` on the user's active,
  writable integration `integration_id`.

  `calendar_id` may be `nil` for an integration whose calendars have not been
  discovered, which is written to through the provider's own default; any
  other value must name one of its writable calendars. Anything else, an
  integration of another user's included, is `{:error, :not_found}`.
  """
  @spec target(pos_integer(), pos_integer(), String.t() | nil) ::
          {:ok, target()} | {:error, :not_found}
  def target(user_id, integration_id, calendar_id) do
    with {:ok, integration} <- owned_active_integration(user_id, integration_id),
         true <- Calendar.writable_integrations([integration]) != [],
         true <- writable_calendar?(integration, calendar_id) do
      {:ok, %{user_id: user_id, integration: integration, calendar_id: calendar_id}}
    else
      _not_writable -> {:error, :not_found}
    end
  end

  @doc """
  Writes the events of `plan` to `target`, one after another.

  A failed write is counted and the import carries on, unless the provider
  refused in a way every later write would repeat (`#{inspect(@fatal_errors)}`),
  in which case it stops and names the reason under `:halted`. After
  #{@max_failures_in_a_row} failures in a row it stops as `:unavailable`.

  A series whose rule Outlook cannot hold is refused before anything is sent
  (`Outlook.RecurrenceConverter`) and counted under `:rules_refused`, not as
  a failure: retrying it would be refused the same way. One Outlook would
  move onto months' last days is such a series too, and is also counted
  under `:month_end_refused` (a part of `:rules_refused`) so the organiser
  can be told why. A calendar Tymeslot writes no repeat rules to at all
  (`ProviderConfig.writes_repeat_rules?/1`: Exchange) refuses every series,
  each also counted under `:series_refused`, rather than getting its first
  date alone. None of these counts towards the failures in a row: the
  calendar answered nothing.

  Options:

    * `:on_progress` - called with the number of events handled so far after
      each one, so a caller can show progress.
  """
  @spec run(target(), plan(), keyword()) :: summary()
  def run(target, %{events: events}, opts \\ []) do
    on_progress = Keyword.get(opts, :on_progress, fn _done -> :ok end)

    initial = %{
      total: length(events),
      created: 0,
      failed: 0,
      failed_titles: [],
      exclusions_dropped: 0,
      rules_refused: 0,
      month_end_refused: 0,
      series_refused: 0,
      halted: nil,
      failed_in_a_row: 0
    }

    summary =
      events
      |> Enum.with_index(1)
      |> Enum.reduce_while(initial, fn {event, done}, acc ->
        acc = write_event(event, target, acc)
        on_progress.(done)
        if acc.halted, do: {:halt, acc}, else: {:cont, acc}
      end)

    summary
    |> Map.delete(:failed_in_a_row)
    |> Map.update!(:failed_titles, &Enum.reverse/1)
  end

  @doc """
  Runs `fun` as the user's only import, or returns `{:error, :already_running}`
  while another of theirs is under way, from any tab or session.

  The claim is a global name held by the calling process, so it lapses with
  that process even when it crashes.
  """
  @spec exclusively(pos_integer(), (-> result)) :: result | {:error, import_error()}
        when result: term()
  def exclusively(user_id, fun) do
    name = lock_name(user_id)

    case :global.register_name(name, self()) do
      :yes ->
        try do
          fun.()
        after
          :global.unregister_name(name)
        end

      :no ->
        {:error, :already_running}
    end
  end

  @doc "Whether an import of the user's is under way."
  @spec running?(pos_integer()) :: boolean()
  def running?(user_id), do: :global.whereis_name(lock_name(user_id)) != :undefined

  defp lock_name(user_id), do: {__MODULE__, user_id}

  # --- Parsing ---

  # A byte-order mark ahead of `BEGIN:VCALENDAR` is common in files saved on
  # Windows and is not part of the document.
  defp parse(<<0xEF, 0xBB, 0xBF, rest::binary>>), do: parse(rest)

  defp parse(content) do
    if String.valid?(content) do
      case ICalParser.parse_document(content) do
        {:ok, raw_events, skipped} -> {:ok, raw_events, length(skipped)}
        {:error, reason} when reason in [:too_large, :busy] -> {:error, reason}
        {:error, _reason} -> {:error, :invalid_file}
      end
    else
      {:error, :invalid_file}
    end
  end

  defp cancelled?(raw), do: String.upcase(raw[:status] || "") == "CANCELLED"

  # See `IcsImport.Series` for how overrides change the series they belong to.
  defp build_events(live, cancelled) do
    with {:ok, writes} <- Series.resolve(live, cancelled),
         do: {:ok, Enum.flat_map(writes, &events_of/1)}
  end

  defp events_of({raw, {:series, rule, exclusions}}), do: [event_data(raw, rule, exclusions)]

  # What the event says is read once: it may be long, and the dates many.
  defp events_of({raw, {:on, starts}}) do
    event = event_data(raw, nil, [])
    Enum.map(starts, &on(event, &1))
  end

  defp on(%{start_time: %Date{} = from, end_time: to} = event, start),
    do: %{event | start_time: start, end_time: Date.add(start, Date.diff(to, from))}

  defp on(%{start_time: from, end_time: to} = event, start),
    do: %{event | start_time: start, end_time: DateTime.add(start, DateTime.diff(to, from))}

  defp event_data(raw, rule, exclusions) do
    all_day = is_struct(raw.start_time, Date)
    zone = known_zone(raw[:timezone])

    Map.reject(
      %{
        summary: clean_text(raw[:summary]) || "",
        description: clean_text(raw[:description]),
        location: clean_text(raw[:location]),
        start_time: raw.start_time,
        end_time: end_time(raw.start_time, raw.end_time, zone),
        all_day: all_day,
        timezone: if(all_day, do: zone, else: zone || @utc),
        # The zone a CalDAV calendar writes a timed series in, so it keeps
        # the file's local time across DST (`TimeZoneComponent.series_zone/1`).
        series_timezone: zone,
        recurrence_rule: rule,
        recurrence_exceptions: exclusions,
        transparency: transparency(raw[:transparency])
      },
      fn {_key, value} -> value in [nil, []] end
    )
  end

  # PostgreSQL rejects a null byte, which is valid UTF-8 and would otherwise
  # reach the cached copy of the event the next sync reads back.
  defp clean_text(nil), do: nil
  defp clean_text(text), do: String.replace(text, "\x00", "")

  # An event keeps the name of a zone only the file knows when no other has the
  # same clock (`OwnZones`); its time is already in UTC, and a provider would
  # only refuse the name.
  defp known_zone(zone) when is_binary(zone), do: if(Timezones.valid?(zone), do: zone)
  defp known_zone(_zone), do: nil

  # A DTEND must share its DTSTART's value type, but files in the wild mix
  # them, and every provider's builder assumes they match. An import writes a
  # real event into the host's calendar, which cannot be zero length, so an
  # end that is missing or not after the start falls back to a default
  # length: a day for an all-day event, an hour for a timed one. The parser
  # reads a timed DTSTART with no end as a moment (RFC 5545 §3.6.1), which a
  # feed can show but a calendar write refuses.
  defp end_time(%Date{} = start, end_value, zone) do
    case end_value && to_date(end_value, zone) do
      %Date{} = end_date ->
        if Date.after?(end_date, start), do: end_date, else: Date.add(start, 1)

      nil ->
        Date.add(start, 1)
    end
  end

  defp end_time(%DateTime{} = start, end_value, zone) do
    case end_value && to_datetime(end_value, zone) do
      %DateTime{} = end_at ->
        if DateTime.after?(end_at, start), do: end_at, else: DateTime.add(start, 1, :hour)

      nil ->
        DateTime.add(start, 1, :hour)
    end
  end

  defp to_date(%Date{} = date, _zone), do: date

  defp to_date(%DateTime{} = at, zone),
    do: at |> DateTime.shift_zone!(zone || @utc) |> DateTime.to_date()

  defp to_datetime(%DateTime{} = at, _zone), do: at

  defp to_datetime(%Date{} = date, zone) do
    date
    |> DateTimeUtils.create_datetime_safe(~T[00:00:00], zone || @utc)
    |> DateTime.shift_zone!(@utc)
  end

  defp transparency("transparent"), do: :transparent
  defp transparency("opaque"), do: :opaque
  defp transparency(_other), do: nil

  defp count_series(events), do: Enum.count(events, &Map.has_key?(&1, :recurrence_rule))

  # --- Writing ---

  defp owned_active_integration(user_id, integration_id) do
    case CalendarIntegrationQueries.get_for_user(integration_id, user_id) do
      {:ok, %{is_active: true, paused_by_system_at: nil} = integration} -> {:ok, integration}
      _missing_or_inactive -> {:error, :not_found}
    end
  end

  defp writable_calendar?(%{calendar_list: list}, nil), do: list in [nil, []]

  defp writable_calendar?(%{calendar_list: list}, calendar_id),
    do: Enum.any?(Calendar.writable_calendars(list), &(&1.id == calendar_id))

  defp write_event(event, %{integration: integration} = target, acc) do
    data =
      Map.merge(event, %{
        uid: ICalBuilder.generate_uid(),
        calendar_integration_id: integration.id,
        calendar_id: target.calendar_id
      })

    case create_event(data, integration, target.user_id) do
      {:ok, _created} ->
        %{
          acc
          | created: acc.created + 1,
            failed_in_a_row: 0,
            exclusions_dropped: acc.exclusions_dropped + dropped_exclusions(event, integration)
        }

      # The calendar answered, so it says nothing about whether the next
      # event can be written.
      {:error, :rule_not_supported_by_outlook} ->
        %{acc | rules_refused: acc.rules_refused + 1}

      {:error, :day_missing_in_some_months} ->
        %{
          acc
          | rules_refused: acc.rules_refused + 1,
            month_end_refused: acc.month_end_refused + 1
        }

      {:error, :series_not_writable} ->
        %{
          acc
          | rules_refused: acc.rules_refused + 1,
            series_refused: acc.series_refused + 1
        }

      {:error, reason} ->
        in_a_row = acc.failed_in_a_row + 1

        %{
          acc
          | failed: acc.failed + 1,
            failed_in_a_row: in_a_row,
            failed_titles: sample_title(acc.failed_titles, event.summary),
            halted: halt_reason(reason, in_a_row)
        }
    end
  end

  defp halt_reason(reason, _in_a_row) when reason in @fatal_errors, do: reason
  defp halt_reason(_reason, in_a_row) when in_a_row >= @max_failures_in_a_row, do: :unavailable
  defp halt_reason(_reason, _in_a_row), do: nil

  # One event a provider or builder cannot cope with is one failed event, not
  # the end of an import that has already written the events before it.
  defp create_event(data, integration, user_id) do
    if Map.has_key?(data, :recurrence_rule) and
         not ProviderConfig.writes_repeat_rules?(integration.provider),
       do: {:error, :series_not_writable},
       else: CalendarEvents.create_event(data, {integration.id, user_id})
  rescue
    exception ->
      Logger.error("ICS import could not write an event",
        user_id: user_id,
        integration_id: integration.id,
        error: LogFormat.reason(exception),
        stacktrace: LogFormat.stacktrace(__STACKTRACE__)
      )

      {:error, :crashed}
  end

  defp dropped_exclusions(%{recurrence_exceptions: [_one | _more]}, %{provider: "outlook"}), do: 1
  defp dropped_exclusions(_event, _integration), do: 0

  defp sample_title(titles, title) when length(titles) < @failed_sample_size,
    do: [title | titles]

  defp sample_title(titles, _title), do: titles
end
