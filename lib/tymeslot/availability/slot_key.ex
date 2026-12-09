defmodule Tymeslot.Availability.SlotKey do
  @moduledoc """
  The string that names a bookable time on one of the booker's dates: what a
  time button sends, the booking page's URL carries and the submit reads back.

  It is the time's 12-hour label (`"2:30 AM"`), which names one instant on
  every day but the one the booker's clocks go back, when an hour of labels
  happens twice. There the plain label is the first occurrence, as
  `DateTimeUtils.resolve_local/3` reads it, and the second carries its UTC
  offset (`"2:30 AM +10:00"`).

  Only a fixed-date type's planned sessions (`Availability.SessionSlots`) are
  offered in the second occurrence; a schedule's own times there are left out
  (`Availability.SlotGrid`).
  """

  alias Tymeslot.Availability.TimeSlots
  alias Tymeslot.Utils.DateTimeUtils

  @offset ~r/\A(.+) ([+-])(\d{2}):(\d{2})\z/

  @doc "The key of `local`, a start in the booker's time zone."
  @spec format(DateTime.t()) :: String.t()
  def format(%DateTime{} = local) do
    label = TimeSlots.format_datetime_slot(local)
    if second_occurrence?(local), do: "#{label} #{iso_offset(offset(local))}", else: label
  end

  @doc """
  The clock time a key names, with the UTC offset in seconds when it names
  the second occurrence of a repeated time, else nil.
  """
  @spec parse(String.t()) :: {:ok, {Time.t(), integer() | nil}} | {:error, atom()}
  def parse(key) when is_binary(key) do
    {label, offset} = split(key)

    with {:ok, time} <- DateTimeUtils.parse_time_string(label), do: {:ok, {time, offset}}
  end

  @doc """
  The instant `key` names on `date` in `timezone`. A key names nothing
  (`{:error, :invalid_time}`) when its time falls in the hour the clocks
  skip, since no such time is ever offered, or when it carries an offset
  where that time is not repeated, or not with that offset.
  """
  @spec resolve(Date.t(), String.t(), String.t()) :: {:ok, DateTime.t()} | {:error, term()}
  def resolve(%Date{} = date, key, timezone) do
    case parse(key) do
      {:ok, {time, nil}} -> resolve_first(date, time, timezone)
      {:ok, {time, offset}} -> resolve_second(DateTime.new(date, time, timezone), offset)
      {:error, reason} -> {:error, reason}
    end
  end

  # `DateTimeUtils.resolve_local/3` moves a skipped time to the end of the
  # gap, which suits reading a schedule but would book a time the booker
  # never picked.
  defp resolve_first(date, time, timezone) do
    case DateTime.new(date, time, timezone) do
      {:gap, _just_before, _just_after} -> {:error, :invalid_time}
      _exists -> DateTimeUtils.resolve_local(date, time, timezone)
    end
  end

  defp resolve_second({:ambiguous, _first, second}, offset) do
    if offset(second) == offset, do: {:ok, second}, else: {:error, :invalid_time}
  end

  defp resolve_second(_not_repeated, _offset), do: {:error, :invalid_time}

  @doc "Whether `local` is the second occurrence of a time its zone's clocks repeat."
  @spec second_occurrence?(DateTime.t()) :: boolean()
  def second_occurrence?(%DateTime{} = local) do
    case DateTime.new(DateTime.to_date(local), DateTime.to_time(local), local.time_zone) do
      {:ambiguous, _first, second} -> DateTime.compare(second, local) == :eq
      _once -> false
    end
  end

  defp split(key) do
    case Regex.run(@offset, key, capture: :all_but_first) do
      [label, sign, hours, minutes] ->
        seconds = String.to_integer(hours) * 3600 + String.to_integer(minutes) * 60
        {label, if(sign == "-", do: -seconds, else: seconds)}

      nil ->
        {key, nil}
    end
  end

  defp offset(%DateTime{utc_offset: utc_offset, std_offset: std_offset}),
    do: utc_offset + std_offset

  defp iso_offset(seconds) do
    sign = if seconds < 0, do: "-", else: "+"
    minutes = seconds |> abs() |> div(60)
    "#{sign}#{pad(div(minutes, 60))}:#{pad(rem(minutes, 60))}"
  end

  defp pad(number), do: number |> Integer.to_string() |> String.pad_leading(2, "0")
end
