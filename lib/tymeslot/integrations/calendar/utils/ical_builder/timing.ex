defmodule Tymeslot.Integrations.Calendar.ICalBuilder.Timing do
  @moduledoc """
  Writing a date or date-time property in the form of a series' `DTSTART`.

  Every member of a recurring event stored as one CalDAV resource names its
  timing the way the master's `DTSTART` does: an `EXDATE` and a
  `RECURRENCE-ID` only match a slot in that value type and zone (RFC 5545
  §3.8.5.1, §3.8.4.4), and an override's own `DTSTART` belongs in the same
  form so the series reads the same in every client. `Properties.build_dtstart/2`
  writes a one-off event in UTC, which is wrong inside a zoned series: a UTC
  override of a Berlin series is a different wall clock on either side of a
  DST change for every client that shows it in the series' zone.

  The reference line is the master's `DTSTART` as the server wrote it; its
  parameters are copied as written. Its form is one of:

    * `VALUE=DATE` (or an eight-digit value): a date, `YYYYMMDD`.
    * A value ending in `Z`: a UTC instant, `YYYYMMDDTHHMMSSZ`.
    * A `TZID` parameter: the wall clock in that zone, `YYYYMMDDTHHMMSS`.
    * Neither: a floating wall clock, `YYYYMMDDTHHMMSS`.

  The zone a wall clock is read in is the reference's own `TZID`, cleaned the
  way the sync's parser cleans it (`Tymeslot.Timezones.sanitize/1`, which
  also maps Windows names), because the reference is the series' master and
  its zone is the series' zone, whatever zone the row being edited carries.
  A floating wall clock leaves the zone to the caller, who has it from the cached
  row: it names none, and the sync places it on the clock of the calendar's owner
  (`ICalNormaliser.FloatingTimes`), recording on the row whose that was. One
  the caller has no zone for either is read in UTC. A UTC reference and a date
  have no zone.

  A `TZID` no time zone database knows, one the document's own `VTIMEZONE`
  defines, is a clock nothing can be written on (`placeable?/1`): the row of
  such an event holds instants only, and a wall clock made from them would name
  another time than the one meant. Such a line is refused.
  """

  alias Tymeslot.Integrations.Calendar.ICalBuilder.ContentLines
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Format
  alias Tymeslot.Timezones

  @doc """
  Whether `reference`, a `DTSTART` line, names a date rather than a
  date-time.
  """
  @spec date?(String.t()) :: boolean()
  def date?(reference) do
    {name_and_params, value} = ContentLines.split_value(reference)
    type = ContentLines.parameter(name_and_params, "VALUE")

    (is_binary(type) and String.upcase(type) == "DATE") or
      Regex.match?(~r/^\d{8}$/, String.trim(value))
  end

  @doc """
  The IANA zone of the series whose `DTSTART` is `reference`: its `TZID`,
  sanitised, when a time zone database knows it; `fallback` for a floating time,
  and, to compare two readings of one document by, for a `TZID` only the
  document's `VTIMEZONE` defines; and `nil` for a UTC time or a date.
  """
  @spec zone(String.t(), String.t() | nil) :: String.t() | nil
  def zone(reference, fallback) do
    {name_and_params, value} = ContentLines.split_value(reference)

    case form(reference, name_and_params, value) do
      :floating ->
        blank_to_nil(fallback)

      # A date can stand beside a `TZID` all the same, against RFC 5545 §3.2.19.
      :date ->
        nil

      _named_or_none ->
        case ContentLines.tzid(name_and_params) do
          nil -> nil
          tzid -> known_zone(Timezones.sanitize(tzid)) || blank_to_nil(fallback)
        end
    end
  end

  @doc """
  Whether a time can be written in the form of `reference`, a `DTSTART` line:
  false only for a `TZID` no time zone database knows.
  """
  @spec placeable?(String.t()) :: boolean()
  def placeable?(reference) do
    {name_and_params, value} = ContentLines.split_value(reference)

    form(reference, name_and_params, value) != :zoned or
      known_zone(name_and_params |> ContentLines.tzid() |> Timezones.sanitize()) != nil
  end

  @doc """
  Whether `reference`, a `DTSTART` line, is a floating wall clock: a
  date-time with neither a `TZID` nor a `Z`.
  """
  @spec floating?(String.t()) :: boolean()
  def floating?(reference) do
    {name_and_params, value} = ContentLines.split_value(reference)
    form(reference, name_and_params, value) == :floating
  end

  @doc "Whether `reference`, a `DTSTART` line, is a UTC instant: a value ending in `Z`."
  @spec utc?(String.t()) :: boolean()
  def utc?(reference) do
    {name_and_params, value} = ContentLines.split_value(reference)
    form(reference, name_and_params, value) == :utc
  end

  @doc """
  The property `name` with `value` (a `Date` or a UTC `DateTime`) written in
  the form of `reference`, a wall clock in `zone/2` of it. `timezone` is the
  zone the caller resolved for the series, `zone/2`'s fallback.

  Returns `{:error, :value_type_change}` when `value` is a date and the
  reference a date-time, or the reverse, and `{:error, :unknown_timezone}`
  when the reference names a zone nothing can be placed in (`placeable?/1`).
  """
  @spec line(String.t(), Date.t() | DateTime.t(), String.t(), String.t() | nil) ::
          {:ok, String.t()} | {:error, :value_type_change | :unknown_timezone}
  def line(name, value, reference, timezone) do
    {name_and_params, reference_value} = ContentLines.split_value(reference)
    params = ContentLines.parameters(name_and_params)
    form = form(reference, name_and_params, reference_value)

    zone = if placeable?(reference), do: zone(reference, timezone)

    with {:ok, stamp} <- stamp(value, form, zone) do
      {:ok, Enum.join([name | params], ";") <> ":" <> stamp}
    end
  end

  @doc """
  A `Date` end boundary as a date property's value demands it: exclusive,
  and at least a day after `start` (RFC 5545 §3.6.1), as
  `Properties.build_dtend/1` writes it for a new event.
  """
  @spec exclusive_end(Date.t(), Date.t()) :: Date.t()
  def exclusive_end(%Date{} = end_date, %Date{} = start) do
    if Date.compare(end_date, start) == :gt, do: end_date, else: Date.add(start, 1)
  end

  @doc """
  `:ok` when `changes` carry no `:start_time`, or one of the value type of
  `reference` (a `Date` for a date `DTSTART`, a `DateTime` otherwise), and
  `{:error, :value_type_change}` when they do not.
  """
  @spec ensure_value_type(String.t(), map()) :: :ok | {:error, :value_type_change}
  def ensure_value_type(reference, %{start_time: start}) when is_struct(start) do
    if match?(%Date{}, start) == date?(reference),
      do: :ok,
      else: {:error, :value_type_change}
  end

  def ensure_value_type(_reference, _changes), do: :ok

  @doc """
  The end a payload's `finish` stands for: `exclusive_end/2` of it for a
  date, as written, for an instant.
  """
  @spec end_boundary(Date.t() | DateTime.t(), Date.t() | DateTime.t() | nil) ::
          Date.t() | DateTime.t()
  def end_boundary(%Date{} = finish, %Date{} = start), do: exclusive_end(finish, start)
  def end_boundary(finish, _start), do: finish

  defp form(reference, name_and_params, value) do
    cond do
      date?(reference) -> :date
      String.ends_with?(String.trim(value), ["Z", "z"]) -> :utc
      ContentLines.tzid(name_and_params) -> :zoned
      true -> :floating
    end
  end

  defp stamp(%Date{} = date, :date, _timezone), do: {:ok, Format.format_date(date)}
  defp stamp(%Date{}, _datetime_form, _timezone), do: {:error, :value_type_change}
  defp stamp(%DateTime{}, :date, _timezone), do: {:error, :value_type_change}

  defp stamp(%DateTime{} = datetime, :utc, _timezone),
    do: {:ok, Format.format_datetime(DateTime.shift_zone!(datetime, "Etc/UTC"))}

  defp stamp(%DateTime{}, :zoned, nil), do: {:error, :unknown_timezone}
  defp stamp(%DateTime{} = datetime, :zoned, zone), do: wall_clock(datetime, zone)
  defp stamp(%DateTime{} = datetime, :floating, zone), do: wall_clock(datetime, zone || "Etc/UTC")

  defp wall_clock(datetime, zone) do
    case DateTime.shift_zone(datetime, zone) do
      {:ok, local} -> {:ok, local |> DateTime.to_naive() |> Format.format_naive_datetime()}
      {:error, _reason} -> {:error, :unknown_timezone}
    end
  end

  defp known_zone(zone) when is_binary(zone) do
    case DateTime.shift_zone(~U[2020-06-15 12:00:00Z], zone) do
      {:ok, _shifted} -> zone
      {:error, _reason} -> nil
    end
  end

  defp known_zone(_none), do: nil

  defp blank_to_nil(zone) when is_binary(zone) and zone != "", do: zone
  defp blank_to_nil(_none), do: nil
end
