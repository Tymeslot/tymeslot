defmodule Tymeslot.Integrations.Calendar.CalDAV.SeriesTiming do
  @moduledoc """
  What the stored document of a recurring event says about when it occurs,
  compared by meaning.

  A server rewrites what it is sent: it reorders properties, folds lines
  elsewhere, adds the parts of a rule that go without saying. So whether a
  write reached it cannot be told by comparing documents byte for byte. The
  master's `DTSTART`, `RRULE`, `EXDATE`s and duration survive the rewriting
  as values, and a write is stored whole or not at all, so those of them the
  write changed say whether it arrived (`compare/4`).
  """

  alias Tymeslot.Integrations.Calendar.ICalBuilder.ContentLines
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Series.Document
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Series.Length
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Series.Shift
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Timing
  alias Tymeslot.Integrations.Calendar.Recurrence.RRule
  alias Tymeslot.Integrations.Calendar.RecurrenceExpander
  alias Tymeslot.Utils.DateTimeUtils

  @utc "Etc/UTC"

  # In the order they are asked which side of the write a document is on: the
  # start is what nobody else is likely to have changed meanwhile, while
  # another client may well have cancelled one more occurrence.
  @properties [:start, :rule, :exceptions, :duration]

  @typedoc """
  Which side of a write a document is on:

    * `:applied` - everything the write changed reads as it was sent;
    * `:unchanged` - it reads as it did before the write;
    * `:changed` - it reads as neither, so somebody else changed it;
    * `:unproven` - the write changed nothing these properties say, a title
      or the guests only, so they cannot tell.
  """
  @type verdict :: :applied | :unchanged | :changed | :unproven

  @doc """
  Whether `current`, the document the server holds, is `sent`, written over
  `before`. `timezone` stands in for a zone only the document's own
  `VTIMEZONE` defines, as for `ICalBuilder.Series`.
  """
  @spec compare(String.t(), String.t(), String.t(), String.t() | nil) :: verdict()
  def compare(before, sent, current, timezone) do
    [before, sent, current] = Enum.map([before, sent, current], &read(&1, timezone))

    case Enum.filter(@properties, &(before[&1] != sent[&1])) do
      [] ->
        :unproven

      [first | _rest] = written ->
        cond do
          Enum.all?(written, &(current[&1] == sent[&1])) -> :applied
          current[first] == before[first] -> :unchanged
          true -> :changed
        end
    end
  end

  @doc """
  Whether the write of `sent` over `before` moves the series. Such an edit
  adds to what it finds, so making it twice moves the series twice; any other
  leaves the same document however often it is made.
  """
  @spec moved?(String.t(), String.t(), String.t() | nil) :: boolean()
  def moved?(before, sent, timezone),
    do: read(before, timezone).start != read(sent, timezone).start

  @doc """
  Whether the series in `document` ends before the slot `key` names, by its
  rule's `UNTIL` or by a `COUNT` that has run out. Splitting it there would
  give the second half a rule that ends before it starts. False for a series
  whose slots cannot be told (`ICalBuilder.Timing.placeable?/1`), whose split is
  refused as such.
  """
  @spec ends_before?(String.t(), String.t(), String.t() | nil) :: boolean()
  def ends_before?(document, key, timezone) do
    {properties, zone} = master(document, timezone)
    {_components, key} = Document.open(document, key, timezone)

    with dtstart when is_binary(dtstart) <- ContentLines.find("DTSTART", properties),
         true <- Timing.placeable?(dtstart),
         line when is_binary(line) <- ContentLines.find("RRULE", properties),
         rule_value = placed_rule(line, dtstart, zone),
         {:ok, rule} <- RRule.parse(rule_value),
         {:ok, start} <- Shift.wall(dtstart, zone, timezone),
         {:ok, slot} <- Shift.key_wall(key) do
      slot = instant(slot, zone)
      first = first_date(dtstart, start, zone)

      until_passed?(rule, slot, zone) or count_spent?(rule, rule_value, {first, start}, slot)
    else
      _unreadable -> false
    end
  end

  defp first_date(dtstart, start, zone) do
    if Timing.date?(dtstart), do: NaiveDateTime.to_date(start), else: instant(start, zone)
  end

  defp until_passed?(rule, slot, zone) do
    case RRule.until_instant(rule, zone || @utc) do
      nil -> false
      until -> DateTime.before?(until, slot)
    end
  end

  defp count_spent?(%RRule{count: count} = rule, value, {first, start}, slot)
       when is_integer(count),
       do:
         RecurrenceExpander.countable?(rule) and
           RecurrenceExpander.count_before(value, first, slot, start) >= count

  defp count_spent?(_rule, _value, _first, _slot), do: false

  # A document without a master says nothing about when a series occurs, and
  # reads as nothing for each property.
  defp read(document, timezone) do
    {properties, zone} = master(document, timezone)
    dtstart = ContentLines.find("DTSTART", properties)

    %{
      start: start(dtstart, timezone),
      rule: rule(ContentLines.find("RRULE", properties), dtstart, zone),
      exceptions: exceptions(properties, zone, timezone),
      duration: duration(dtstart, properties, {zone, timezone})
    }
  end

  defp duration(nil, _properties, _zones), do: nil

  # In seconds, since a server may store a DURATION as the DTEND it comes to.
  defp duration(dtstart, properties, {zone, timezone} = zones) do
    with {:ok, length} <- Length.of(properties, zones),
         {:ok, start} <- Shift.wall(dtstart, zone, timezone),
         do: Length.seconds_from(length, start, zone)
  end

  defp master(document, timezone) do
    components = Document.components(document)

    case Enum.find(components, &Document.master?/1) do
      {:vevent, items} ->
        {Document.properties(items), Document.series_zone(components, timezone)}

      nil ->
        {[], timezone}
    end
  end

  defp start(nil, _timezone), do: nil
  defp start(line, timezone), do: {Timing.date?(line), Shift.wall(line, @utc, timezone)}

  defp rule(nil, _dtstart, _zone), do: nil

  defp rule(line, dtstart, zone) do
    case line |> placed_rule(dtstart, zone) |> RRule.parse() do
      {:ok, rule} ->
        %{
          rule
          | until: RRule.until_instant(rule, zone || @utc),
            by_day: sorted(rule.by_day),
            by_month_day: sorted(rule.by_month_day),
            by_month: sorted(rule.by_month),
            by_set_pos: sorted(rule.by_set_pos),
            week_start: rule.week_start || 1,
            other: Enum.sort(rule.other)
        }

      :error ->
        value(line)
    end
  end

  # The rule of an `RRULE` line as the sync reads it: a floating series' end is
  # placed with the series (`ICalNormaliser.FloatingTimes`).
  defp placed_rule(line, dtstart, zone) do
    if is_binary(dtstart) and Timing.floating?(dtstart),
      do: line |> value() |> RRule.place_until(zone || @utc),
      else: value(line)
  end

  defp sorted(nil), do: nil
  defp sorted(values), do: Enum.sort(values)

  # Every excluded slot on the series' wall clock, however the values are
  # spread over lines. A value that cannot be read stands for itself.
  defp exceptions(properties, zone, timezone) do
    properties
    |> Enum.filter(&(ContentLines.property_name(&1) == "EXDATE"))
    |> Enum.flat_map(fn line ->
      {name_and_params, values} = ContentLines.split_value(line)

      for value <- String.split(values, ",") do
        case Shift.wall(name_and_params <> ":" <> value, zone, timezone) do
          {:ok, wall} -> NaiveDateTime.to_iso8601(wall)
          :error -> value
        end
      end
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp value(line), do: line |> ContentLines.split_value() |> elem(1) |> String.trim()

  # A wall clock on the series' clock, read as a split reads it.
  defp instant(wall, zone) do
    DateTimeUtils.create_datetime_safe(
      NaiveDateTime.to_date(wall),
      NaiveDateTime.to_time(wall),
      zone || @utc
    )
  end
end
