defmodule Tymeslot.Integrations.Calendar.ICalBuilder.Series.Length do
  @moduledoc """
  How long the occurrences of a recurring event last, and writing it.

  Every occurrence lasts exactly as long as the first when the series states
  its end (`DTEND`, RFC 5545 §3.8.5.3), so a length is measured between
  instants, never between two readings of the clock: on a night the clocks
  change, 22:00 to 03:00 is an hour more or less than on any other. A
  `DURATION` can hold whole days besides, which mean the same time of day that
  many days later whatever the clocks do (§3.3.6), so a length is both.
  """

  alias Tymeslot.Integrations.Calendar.ICalBuilder.ContentLines
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Series.Document
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Series.Shift
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Timing
  alias Tymeslot.Integrations.Calendar.ICalNormaliser.Expansion
  alias Tymeslot.Utils.DateTimeUtils.Duration

  @day 86_400

  # What the sync's parser takes a timed event to last when it cannot read the
  # DURATION, so an edit compares like with like.
  @unreadable_timed_duration 3_600

  @typedoc "Days on the clock, then seconds of elapsed time."
  @type t :: {days :: non_neg_integer(), seconds :: integer()}

  @typedoc "The series' zone, and the zone to read a `TZID` no time zone database knows in."
  @type zones :: {String.t() | nil, String.t() | nil}

  @doc """
  The length of the `VEVENT` made of `items`. As the sync's parser reads it,
  one that states neither a `DTEND` nor a `DURATION` lasts no time at all, or a
  day from a date (RFC 5545 §3.6.1), and one whose `DURATION` is unreadable an
  hour, or a day. `:error` when its timing cannot be read.
  """
  @spec of([Document.item()], zones()) :: {:ok, t()} | :error
  def of(items, zones) do
    properties = Document.properties(items)
    start = ContentLines.find("DTSTART", properties)
    finish = ContentLines.find("DTEND", properties)
    stated = ContentLines.find("DURATION", properties)

    cond do
      is_nil(start) -> :error
      finish -> between(start, finish, zones)
      stated -> {:ok, stated_length(stated, Timing.date?(start))}
      Timing.date?(start) -> {:ok, {1, 0}}
      true -> {:ok, {0, 0}}
    end
  end

  defp between(start, finish, {zone, fallback} = zones) do
    with {:ok, from} <- Shift.instant(start, zone, fallback),
         {:ok, to} <- end_instant(start, finish, zones),
         do: {:ok, {0, DateTime.diff(to, from)}}
  end

  # A timed event may end on a date, which is midnight on the event's own clock
  # as the sync reads it.
  defp end_instant(start, finish, {zone, fallback}) do
    if Timing.date?(finish) and not Timing.date?(start) do
      with {:ok, midnight} <- Shift.wall(finish, zone, fallback),
           do:
             {:ok,
              Expansion.midnight(NaiveDateTime.to_date(midnight), clock(start, zone, fallback))}
    else
      Shift.instant(finish, zone, fallback)
    end
  end

  defp clock(start, zone, fallback) do
    if Timing.utc?(start),
      do: "Etc/UTC",
      else: Timing.zone(start, fallback) || zone || "Etc/UTC"
  end

  defp stated_length(line, date?) do
    {_name, value} = ContentLines.split_value(line)

    case Duration.parse_nominal(String.trim(value)) do
      {:ok, length} -> length
      {:error, _reason} -> if date?, do: {1, 0}, else: {0, @unreadable_timed_duration}
    end
  end

  @doc """
  The seconds an occurrence of `length` lasts when it starts at `wall`, a wall
  clock in `zone` (UTC when `nil`).
  """
  @spec seconds_from(t(), NaiveDateTime.t(), String.t() | nil) :: integer()
  def seconds_from({0, seconds}, _wall, _zone), do: seconds

  def seconds_from({days, seconds}, wall, zone) do
    finish = NaiveDateTime.add(wall, days, :day)
    DateTime.diff(Shift.placed(finish, zone), Shift.placed(wall, zone)) + seconds
  end

  @doc "The seconds from `start` to `finish`, both dates or both instants."
  @spec span(Date.t() | DateTime.t(), Date.t() | DateTime.t()) :: {:ok, integer()} | :error
  def span(%Date{} = start, %Date{} = finish), do: {:ok, Date.diff(finish, start) * @day}
  def span(%DateTime{} = start, %DateTime{} = finish), do: {:ok, DateTime.diff(finish, start)}
  def span(_start, _finish), do: :error

  @doc """
  `moved`, the items `original` after a move on the wall clock, lasting as long
  as they did: a `DTEND` moved to or from a night the clocks change would make
  the event an hour longer or shorter.
  """
  @spec keep([Document.item()], [Document.item()], zones()) ::
          {:ok, [Document.item()]} | {:error, term()}
  def keep(moved, original, zones) do
    case {of(original, zones), of(moved, zones)} do
      {same, same} -> {:ok, moved}
      {{:ok, {0, seconds}}, {:ok, _changed}} -> put(moved, seconds, zones)
      _unreadable -> {:ok, moved}
    end
  end

  @doc """
  Ends the `VEVENT` made of `items` `seconds` after its `DTSTART`, in place of
  the end it states, in the form of its `DTSTART` (`end_line/4`).
  """
  @spec put([Document.item()], integer(), zones()) ::
          {:ok, [Document.item()]} | {:error, term()}
  def put(items, seconds, zones) do
    start = ContentLines.find("DTSTART", Document.properties(items))

    with {:ok, line} <- line_after(start, seconds, zones),
         do: {:ok, Document.replace_properties(items, ["DTEND", "DURATION"], line)}
  end

  defp line_after(start, seconds, {zone, fallback} = zones) do
    if Timing.date?(start) do
      with {:ok, moved} <- Shift.shift_line(start, seconds),
           do: {:ok, "DTEND" <> String.slice(moved, 7..-1//1)}
    else
      case Shift.instant(start, zone, fallback) do
        {:ok, from} -> timed_line_after(start, DateTime.add(from, seconds), seconds, zones)
        :error -> {:error, :unreadable_timing}
      end
    end
  end

  # A length can be written in a zone no end can be.
  defp timed_line_after(start, finish, seconds, zones) do
    with {:error, _unplaceable} <- end_line(start, finish, start, zones),
         do: {:ok, length_line(seconds)}
  end

  @doc """
  The line that ends at `finish` the event whose `DTSTART` line is `start`: a
  `DTEND` in the form of `reference` (`Timing.line/4`, whose refusals it
  returns), or a `DURATION` where a `DTEND` would name another instant, since a
  time the clocks repeat is always read as the first of the two. The `DURATION`
  holds no days, which would not be elapsed time.
  """
  @spec end_line(String.t(), Date.t() | DateTime.t(), String.t(), zones()) ::
          {:ok, String.t()} | {:error, :value_type_change | :unknown_timezone}
  def end_line(start, finish, reference, {zone, fallback}) do
    with {:ok, line} <- Timing.line("DTEND", finish, reference, fallback || zone) do
      with %DateTime{} <- finish,
           {:ok, read} <- Shift.instant(line, zone, fallback),
           true <- DateTime.compare(read, finish) != :eq,
           {:ok, from} <- Shift.instant(start, zone, fallback) do
        {:ok, length_line(DateTime.diff(finish, from))}
      else
        _same_or_unreadable -> {:ok, line}
      end
    end
  end

  defp length_line(seconds), do: "DURATION:" <> stated(max(seconds, 0))

  defp stated(0), do: "PT0S"

  defp stated(seconds) do
    parts = [
      {div(seconds, 3_600), "H"},
      {seconds |> rem(3_600) |> div(60), "M"},
      {rem(seconds, 60), "S"}
    ]

    "PT" <> Enum.map_join(parts, fn {count, unit} -> if count > 0, do: "#{count}#{unit}" end)
  end
end
