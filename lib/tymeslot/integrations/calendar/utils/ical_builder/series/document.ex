defmodule Tymeslot.Integrations.Calendar.ICalBuilder.Series.Document do
  @moduledoc """
  A recurring event's CalDAV resource read as components, for the modules
  that edit one (`ICalBuilder.Series`, `ICalBuilder.Series.Master`).

  A document is a list of top-level lines and `{:vevent, items}` components;
  the items of a `VEVENT` are its property lines and `{:component, lines}` for
  each subcomponent (its `VALARM`s), kept in place so an edit never reorders
  what it does not touch. Lines are unfolded on the way in and folded again
  on the way out (`ICalBuilder.ContentLines`).
  """

  alias Tymeslot.Integrations.Calendar.ICalBuilder.ContentLines
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Series.Shift
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Timing
  alias Tymeslot.Integrations.Calendar.ICalNormaliser
  alias Tymeslot.Integrations.Calendar.ICalNormaliser.Expansion
  alias Tymeslot.Integrations.Calendar.ICalParser
  alias Tymeslot.Integrations.Calendar.VTimezone

  @type item :: String.t() | {:component, [String.t()]}
  @type component :: String.t() | {:vevent, [item()]}

  @typedoc """
  How the series of a document names its slots, and the zones only the document
  defines.
  """
  @type slots :: {Expansion.slots(), %{optional(String.t()) => VTimezone.t()}}

  @doc "Reads `document` as components."
  @spec components(String.t()) :: [component()]
  def components(document), do: document |> ContentLines.split() |> collect_components()

  @doc """
  Reads `document` as components for an edit of the occurrence `key` names, with
  that key. `timezone` is the fallback of `series_zone/2`.

  In a series that starts at a time the clocks skip, a date can be named by the
  time shown on the first date: in the key, for a row a sync has not read again
  yet, and in the `EXDATE`s and `RECURRENCE-ID`s an earlier version wrote. All of
  them are answered by the time the series repeats at
  (`ICalNormaliser.Expansion.repeated_at/3`). Only here can they be told, since a
  split or a move gives the series another start.
  """
  @spec open(String.t(), String.t(), String.t() | nil) :: {[component()], String.t()}
  def open(document, key, timezone) do
    components = components(document)
    zone = series_zone(components, timezone)

    with {:vevent, items} <- Enum.find(components, &master?/1),
         dtstart = ContentLines.find("DTSTART", properties(items)),
         false <- Timing.date?(dtstart),
         {:ok, written} <- Shift.wall(dtstart, zone, timezone),
         {_shown, _written} = skipped <-
           Expansion.skipped_start(written, Shift.placed(written, zone)) do
      by_written_time(components, key, skipped, {zone, timezone})
    else
      _nothing_skipped -> {components, key}
    end
  end

  defp by_written_time(components, key, skipped, {zone, _timezone} = zones) do
    components =
      Enum.map(components, fn
        {:vevent, items} -> {:vevent, Enum.map(items, &slot_line(&1, skipped, zones))}
        line -> line
      end)

    # A key is a wall clock of the series itself.
    {components, slot_value("", key, skipped, {zone, zone})}
  end

  defp slot_line(line, skipped, zones) when is_binary(line) do
    if ContentLines.property_name(line) in ["EXDATE", "RECURRENCE-ID"] do
      {name_and_params, values} = ContentLines.split_value(line)

      slots =
        values |> String.split(",") |> Enum.map(&slot_value(name_and_params, &1, skipped, zones))

      name_and_params <> ":" <> Enum.join(slots, ",")
    else
      line
    end
  end

  defp slot_line(subcomponent, _skipped, _zones), do: subcomponent

  # `value` in its own form; a date names no time.
  defp slot_value(name_and_params, value, skipped, {zone, timezone}) do
    line = name_and_params <> ":" <> value

    with false <- Timing.date?(line),
         {:ok, wall} <- Shift.wall(line, zone, timezone),
         slot = Expansion.repeated_at(wall, skipped, zone),
         {:ok, moved} <- Shift.shift_line(line, NaiveDateTime.diff(slot, wall)) do
      moved |> ContentLines.split_value() |> elem(1)
    else
      _date_or_unreadable -> value
    end
  end

  @doc """
  Writes components back as a folded document. A document left without any
  `VEVENT` holds nothing of the series and is `:empty`; the caller deletes
  the resource rather than storing an empty calendar.
  """
  @spec serialise([component()]) :: {:ok, String.t()} | :empty
  def serialise(components) do
    if Enum.any?(components, &match?({:vevent, _items}, &1)),
      do: {:ok, components |> Enum.flat_map(&component_lines/1) |> ContentLines.join()},
      else: :empty
  end

  @doc "Reads unfolded `VEVENT` body lines as items."
  @spec collect_items([String.t()]) :: [item()]
  def collect_items([]), do: []

  def collect_items(["BEGIN:" <> name = line | rest]) do
    {body, remaining} = ContentLines.take_until(rest, "END:" <> name)
    [{:component, [line | body] ++ ["END:" <> name]} | collect_items(remaining)]
  end

  def collect_items([line | rest]), do: [line | collect_items(rest)]

  @doc "The content lines an item stands for."
  @spec item_lines(item()) :: [String.t()]
  def item_lines({:component, lines}), do: lines
  def item_lines(line), do: [line]

  @doc "The property lines among `items`, subcomponents left out."
  @spec properties([item()]) :: [String.t()]
  def properties(items), do: Enum.filter(items, &is_binary/1)

  @doc "Whether `component` is the series' master: a `VEVENT` with a start and no `RECURRENCE-ID`."
  @spec master?(component()) :: boolean()
  def master?({:vevent, items}) do
    properties = properties(items)

    is_nil(ContentLines.find("RECURRENCE-ID", properties)) and
      is_binary(ContentLines.find("DTSTART", properties))
  end

  def master?(_line), do: false

  @doc """
  How the series in `components` names its slots, for `override_key/2`.
  `timezone` is the fallback of `series_zone/2`.
  """
  @spec slots([component()], String.t() | nil) :: slots()
  def slots(components, timezone) do
    dtstart =
      with {:vevent, items} <- Enum.find(components, &master?/1),
           do: ContentLines.find("DTSTART", properties(items))

    form =
      cond do
        is_nil(dtstart) -> :as_written
        Timing.date?(dtstart) -> :dates
        Timing.floating?(dtstart) -> :as_written
        true -> :in_zone
      end

    lines = components |> Enum.filter(&is_binary/1) |> Enum.join("\n")

    {{form, series_zone(components, timezone)}, VTimezone.parse(lines)}
  end

  @doc """
  The key of the occurrence `component` overrides, its `RECURRENCE-ID` reduced
  the way the sync reduces it (`ICalNormaliser.slot_key/3`); `nil` for a
  component that overrides none, or none that can be read.
  """
  @spec override_key(component(), slots()) :: String.t() | nil
  def override_key({:vevent, items}, {slots, vtimezones}) do
    with line when is_binary(line) <- ContentLines.find("RECURRENCE-ID", properties(items)) do
      {_name, value} = ContentLines.split_value(line)
      ICalNormaliser.slot_key(value, ICalParser.zoned_instant(line, vtimezones), slots)
    end
  end

  def override_key(_line, _slots), do: nil

  @doc "Whether `component` is the override of the occurrence `key` names."
  @spec override_for?(component(), String.t(), slots()) :: boolean()
  def override_for?(component, key, slots), do: override_key(component, slots) == key

  @doc """
  The series' zone: its master's `DTSTART`'s (`Timing.zone/2`), not the zone
  of whichever cached row asked. An override's row carries the zone of its
  own `DTSTART`, which another client may have written in UTC or another
  zone. `timezone` stands in only where the document cannot say, for a reader
  (a writer asks `ensure_placeable/1` first).
  """
  @spec series_zone([component()], String.t() | nil) :: String.t() | nil
  def series_zone(components, timezone) do
    case Enum.find(components, &master?/1) do
      {:vevent, items} -> Timing.zone(ContentLines.find("DTSTART", properties(items)), timezone)
      nil -> timezone
    end
  end

  @doc """
  Whether a slot of the series can be named and its times written:
  `{:error, :unknown_timezone}` when its master, or in a resource without one an
  override, starts in a zone only the document's own `VTIMEZONE` defines
  (`Timing.placeable?/1`).
  """
  @spec ensure_placeable([component()]) :: :ok | {:error, :unknown_timezone}
  def ensure_placeable(components) do
    vevents = Enum.filter(components, &match?({:vevent, _items}, &1))

    starts =
      vevents
      |> Enum.filter(&master?/1)
      |> then(&if(&1 == [], do: vevents, else: &1))
      |> Enum.map(fn {:vevent, items} -> ContentLines.find("DTSTART", properties(items)) end)

    if Enum.all?(starts, &(is_nil(&1) or Timing.placeable?(&1))),
      do: :ok,
      else: {:error, :unknown_timezone}
  end

  @doc """
  Puts `line` in the place of the first property named in `names`, dropping
  the rest, so a `VEVENT` reads in the order the server wrote it; one with
  none of them gains it after its `DTSTART`.
  """
  @spec replace_properties([item()], [String.t()], String.t()) :: [item()]
  def replace_properties(items, names, line) do
    replaced? = &(is_binary(&1) and ContentLines.property_name(&1) in names)

    case Enum.find_index(items, replaced?) do
      nil ->
        insert_after(items, "DTSTART", line)

      index ->
        items
        |> List.replace_at(index, line)
        |> Enum.with_index()
        |> Enum.reject(fn {item, at} -> at != index and replaced?.(item) end)
        |> Enum.map(&elem(&1, 0))
    end
  end

  @doc "Inserts `line` after the last property `name`, or first when there is none."
  @spec insert_after([item()], String.t(), String.t()) :: [item()]
  def insert_after(items, name, line) do
    case last_index(items, name) do
      nil -> [line | items]
      index -> List.insert_at(items, index + 1, line)
    end
  end

  @doc "The index of the last property `name` among `items`, or `nil`."
  @spec last_index([item()], String.t()) :: non_neg_integer() | nil
  def last_index(items, name) do
    items
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.find_value(fn
      {line, index} when is_binary(line) -> if ContentLines.property_name(line) == name, do: index
      _subcomponent -> nil
    end)
  end

  @doc """
  Maps `fun`, which answers `{:ok, value}` or an error, over `list`: the
  mapped list, or the first error.
  """
  @spec map_ok(list(), (term() -> {:ok, term()} | term())) :: {:ok, list()} | term()
  def map_ok(list, fun) do
    result =
      Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
        case fun.(item) do
          {:ok, mapped} -> {:cont, {:ok, [mapped | acc]}}
          error -> {:halt, error}
        end
      end)

    case result do
      {:ok, mapped} -> {:ok, Enum.reverse(mapped)}
      error -> error
    end
  end

  defp collect_components([]), do: []

  defp collect_components(["BEGIN:VEVENT" | rest]) do
    {body, remaining} = ContentLines.take_until(rest, "END:VEVENT")
    [{:vevent, collect_items(body)} | collect_components(remaining)]
  end

  defp collect_components([line | rest]), do: [line | collect_components(rest)]

  defp component_lines({:vevent, items}),
    do: ["BEGIN:VEVENT"] ++ Enum.flat_map(items, &item_lines/1) ++ ["END:VEVENT"]

  defp component_lines(line), do: [line]
end
