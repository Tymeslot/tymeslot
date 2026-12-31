defmodule Tymeslot.Integrations.Calendar.ICalBuilder.Series.Split do
  @moduledoc """
  Splitting a recurring event stored as one CalDAV resource in two at one of
  its occurrences, for an edit of that occurrence and every one after it.
  The public entry points, and the rules they follow, are
  `ICalBuilder.Series.split/5` and `ICalBuilder.Series.truncate/3`; this
  module is their implementation.

  The split is made at the edited occurrence's slot, its original start on
  the wall clock of the series' zone: the occurrence key, or the time the clocks
  skipped to show it there (`Series.Shift.slot/3`). Every value is compared with
  it on that wall clock, whatever form it is written in.

  The tail is a series whose first occurrence is the slot, so an edit of
  "this and every following occurrence" of the original is an edit of every
  occurrence of the tail. It is carried out by `Series.Master` on the tail
  alone, which moves the tail's exceptions, overrides and rule with it and
  refuses exactly the edits it refuses for the whole series.
  """

  alias Tymeslot.Integrations.Calendar.CalDAV.Scheduling
  alias Tymeslot.Integrations.Calendar.ICalBuilder.ContentLines
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Series.Document
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Series.Length
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Series.Master
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Series.Shift
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Series.Uid
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Timing
  alias Tymeslot.Integrations.Calendar.Recurrence.RRule
  alias Tymeslot.Integrations.Calendar.RecurrenceExpander

  # The master's lines that list slots of the series, divided between the
  # two halves value by value.
  @slot_lists ["EXDATE", "RDATE"]

  @typedoc "The two resources a series is split into."
  @type halves :: %{head: String.t(), tail: String.t(), tail_uid: String.t()}

  @doc "See `ICalBuilder.Series.split/5`."
  @spec split(String.t(), String.t(), map(), String.t() | nil, Scheduling.mode()) ::
          {:ok, halves()} | :first_occurrence | {:error, term()}
  def split(document, key, changes, timezone, mode) do
    {components, key} = Document.open(document, key, timezone)
    uid = Uid.successor(document)

    with {:ok, plan} <- plan(components, key, timezone),
         :ok <- ensure_countable(plan),
         :ok <- ensure_occurrences_before(plan),
         :ok <- ensure_on_rule(plan),
         {:ok, head} <- head(components, plan),
         {:ok, tail} <- tail(components, plan),
         {:ok, tail} <- Document.serialise(tail),
         {:ok, tail} <- Uid.put(tail, uid),
         {:ok, tail} <- Master.edit(tail, key, changes, timezone, mode) do
      {:ok, %{head: head, tail: tail, tail_uid: uid}}
    end
  end

  @doc "See `ICalBuilder.Series.truncate/3`."
  @spec truncate(String.t(), String.t(), String.t() | nil) :: {:ok, String.t()} | {:error, term()}
  def truncate(document, key, timezone) do
    {components, key} = Document.open(document, key, timezone)

    with {:ok, plan} <- plan(components, key, timezone),
         :ok <- ensure_occurrences_before(plan) do
      head(components, plan)
    else
      :first_occurrence -> {:error, :first_occurrence}
      error -> error
    end
  end

  # --- Where the series is split ---

  # Everything both halves are read against: the master's DTSTART and rule,
  # the slot on the series' wall clock, how many occurrences the rule makes
  # before it, and the end the head's rule takes.
  defp plan(components, key, timezone) do
    zones = {Document.series_zone(components, timezone), timezone}

    with {:ok, {:vevent, master}} <- find_master(components),
         :ok <- Document.ensure_placeable(components),
         properties = Document.properties(master),
         dtstart = ContentLines.find("DTSTART", properties),
         {:ok, rule} <- find_rule(properties, dtstart, elem(zones, 0)),
         {:ok, shown} <- read(Shift.key_wall(key)),
         {:ok, start} <- read(Shift.wall(dtstart, elem(zones, 0), timezone)) do
      slot = Shift.slot(shown, start, elem(zones, 0))
      first = first_start(dtstart, start, elem(zones, 0))
      at = Shift.placed(slot, elem(zones, 0))

      {:ok,
       %{
         slot: slot,
         shift: NaiveDateTime.diff(slot, start),
         zones: zones,
         slots: Document.slots(components, timezone),
         # Counted the way the sync expands the rule, so the tail's COUNT and the
         # head's end agree with what the sync shows. Exceptions are not left
         # out: RFC 5545 counts an excluded occurrence towards COUNT all the same.
         before: RecurrenceExpander.count_before(rule, first, at, start),
         on_rule?: RecurrenceExpander.makes?(rule, first, at, start),
         countable?: countable?(rule),
         boundary: boundary(dtstart, slot, elem(zones, 0))
       }}
    end
  end

  defp find_master(components) do
    case Enum.find(components, &Document.master?/1) do
      nil -> {:error, :master_not_found}
      master -> {:ok, master}
    end
  end

  # The rule as the sync reads it: a floating series' end is placed with the
  # series, or the last date shown could be one the rule seems not to make.
  defp find_rule(properties, dtstart, zone) do
    case ContentLines.find("RRULE", properties) do
      nil ->
        {:error, :not_recurring}

      line ->
        {_name_and_params, rule} = ContentLines.split_value(line)

        if Timing.floating?(dtstart),
          do: {:ok, RRule.place_until(rule, zone || "Etc/UTC")},
          else: {:ok, rule}
    end
  end

  defp read({:ok, value}), do: {:ok, value}
  defp read(:error), do: {:error, :unreadable_timing}

  # Nothing of the series comes before the slot: the edit is of every
  # occurrence, which the caller writes as one.
  defp ensure_occurrences_before(%{before: 0}), do: :first_occurrence
  defp ensure_occurrences_before(_plan), do: :ok

  # The tail's rule repeats from its start. A slot the rule does not make, such
  # as a date the series lists beside it (`RDATE`), would move every occurrence
  # after it to that date's day and time.
  defp ensure_on_rule(%{on_rule?: true}), do: :ok
  defp ensure_on_rule(_plan), do: {:error, :not_on_rule}

  # The series' first start as the expander takes it.
  defp first_start(dtstart, start, zone) do
    if Timing.date?(dtstart), do: NaiveDateTime.to_date(start), else: Shift.placed(start, zone)
  end

  # The tail's COUNT is the one value the count is written into, so a split
  # of a rule with a COUNT the expander cannot count
  # (`RecurrenceExpander.countable?/1`) is refused, as it is for Google and
  # Outlook, rather than a tail that ends on another date. The head takes an
  # UNTIL whatever the rule, so a truncation needs no count. It is checked
  # before the first occurrence is, since a count that cannot be trusted
  # cannot say which occurrence is the first either.
  defp countable?(rule),
    do: not Map.has_key?(RRule.options(rule), :count) or RecurrenceExpander.countable?(rule)

  defp ensure_countable(%{countable?: true}), do: :ok
  defp ensure_countable(_plan), do: {:error, :unsupported_rule}

  # The head's rule ends before the slot, in the value type of DTSTART
  # (RFC 5545 §3.3.10, see `RRule.end_before/2`).
  defp boundary(dtstart, slot, zone) do
    cond do
      Timing.date?(dtstart) -> NaiveDateTime.to_date(slot)
      Timing.floating?(dtstart) -> slot
      true -> Shift.placed(slot, zone)
    end
  end

  # --- The head: the original resource, ended before the slot ---

  defp head(components, plan) do
    components
    |> Enum.filter(&(not vevent?(&1) or not from_slot?(&1, plan)))
    |> Document.map_ok(fn
      {:vevent, items} = vevent ->
        if Document.master?(vevent),
          do: map_items(items, &head_line(&1, plan)),
          else: {:ok, vevent}

      line ->
        {:ok, line}
    end)
    |> then(fn
      {:ok, components} -> Document.serialise(components)
      error -> error
    end)
  end

  defp head_line(line, plan) do
    case ContentLines.property_name(line) do
      "RRULE" -> {:ok, map_value(line, &RRule.end_before(&1, plan.boundary))}
      name when name in @slot_lists -> keep_values(line, plan.slot, plan.zones, :before)
      _other -> {:ok, line}
    end
  end

  # --- The tail: a new resource, starting at the slot ---

  # Timing and the slot lists only: the tail takes its new UID once it is
  # written out, as any copy of a series does (`Series.Uid`).

  defp tail(components, plan) do
    components
    |> Enum.filter(&(not vevent?(&1) or Document.master?(&1) or from_slot?(&1, plan)))
    |> Document.map_ok(fn
      {:vevent, items} = vevent ->
        if Document.master?(vevent),
          do: tail_master(items, plan),
          else: {:ok, vevent}

      line ->
        {:ok, line}
    end)
  end

  # Every occurrence of a series lasts exactly as long as its first (RFC 5545
  # §3.8.5.3), so the tail's first one has to last as long as the series'.
  defp tail_master(items, plan) do
    with {:ok, {:vevent, moved}} <- map_items(items, &tail_master_line(&1, plan)),
         {:ok, moved} <- Length.keep(moved, items, plan.zones),
         do: {:ok, {:vevent, moved}}
  end

  defp tail_master_line(line, plan) do
    case ContentLines.property_name(line) do
      name when name in ["DTSTART", "DTEND"] -> Shift.shift_line(line, plan.shift)
      "RRULE" -> {:ok, map_value(line, &RRule.reduce_count(&1, plan.before))}
      name when name in @slot_lists -> keep_values(line, plan.slot, plan.zones, :from)
      _other -> {:ok, line}
    end
  end

  # --- Dividing the slots ---

  defp vevent?(component), do: match?({:vevent, _items}, component)

  # Whether an override replaces an occurrence at or after the slot. The
  # master itself is never "from the slot": both halves keep a master.
  defp from_slot?(vevent, plan) do
    with key when is_binary(key) <- Document.override_key(vevent, plan.slots),
         {:ok, wall} <- Shift.key_wall(key) do
      NaiveDateTime.compare(wall, plan.slot) != :lt
    else
      _master_or_unreadable -> false
    end
  end

  @doc """
  Keeps the values of the `EXDATE` or `RDATE` property `line` on one side of
  `slot`, a wall clock on the series' clock: `:before` it for the half of a
  split series that ends there, `:from` it on for the half that starts
  there. `zones` is the series' zone and the zone to read a `TZID` no time
  zone database knows in. A line left with no value is `{:ok, :drop}`.

  Used for the CalDAV halves here, and for the `recurrence` lines of a
  Google series, which are the same properties.
  """
  @spec keep_values(
          String.t(),
          NaiveDateTime.t(),
          {String.t() | nil, String.t() | nil},
          :before | :from
        ) :: {:ok, String.t() | :drop}
  def keep_values(line, slot, zones, side) do
    {name_and_params, values} = ContentLines.split_value(line)

    kept =
      values
      |> String.split(",")
      |> Enum.filter(fn value ->
        case value_wall(name_and_params, value, zones) do
          {:ok, wall} -> NaiveDateTime.compare(wall, slot) == :lt == (side == :before)
          # Unreadable here is unreadable to the sync too: it stays with the
          # original resource rather than being carried.
          :error -> side == :before
        end
      end)

    case kept do
      [] -> {:ok, :drop}
      kept -> {:ok, name_and_params <> ":" <> Enum.join(kept, ",")}
    end
  end

  @doc "Whether the `EXDATE` or `RDATE` property `line` names `slot`, read as `keep_values/4` does."
  @spec lists?(String.t(), NaiveDateTime.t(), {String.t() | nil, String.t() | nil}) :: boolean()
  def lists?(line, slot, zones) do
    {name_and_params, values} = ContentLines.split_value(line)

    values
    |> String.split(",")
    |> Enum.any?(fn value ->
      case value_wall(name_and_params, value, zones) do
        {:ok, wall} -> NaiveDateTime.compare(wall, slot) == :eq
        :error -> false
      end
    end)
  end

  # A period (RDATE) is placed by its start.
  defp value_wall(name_and_params, value, {zone, timezone}) do
    start = value |> String.split("/") |> hd()
    Shift.wall(name_and_params <> ":" <> start, zone, timezone)
  end

  defp map_value(line, fun) do
    {name_and_params, value} = ContentLines.split_value(line)
    name_and_params <> ":" <> fun.(value)
  end

  # Maps the property lines of a VEVENT's items through `fun`, leaving its
  # subcomponents as they are; a line mapped to `:drop` is left out.
  defp map_items(items, fun) do
    items
    |> Document.map_ok(fn
      line when is_binary(line) -> fun.(line)
      subcomponent -> {:ok, subcomponent}
    end)
    |> then(fn
      {:ok, items} -> {:ok, {:vevent, Enum.reject(items, &(&1 == :drop))}}
      error -> error
    end)
  end
end
