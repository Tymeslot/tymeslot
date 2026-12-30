defmodule Tymeslot.Integrations.Calendar.ICalParser.EventLength do
  @moduledoc """
  Where an event ends that states its length (`DURATION`), or nothing at all,
  instead of its end.
  """

  alias Tymeslot.Utils.DateTimeUtils.Duration

  @doc "The end of an event at `start` whose length cannot be told: an hour, or a day."
  @spec default_end(DateTime.t() | Date.t()) :: DateTime.t() | Date.t()
  def default_end(%DateTime{} = start), do: DateTime.add(start, 1, :hour)
  def default_end(%Date{} = start), do: Date.add(start, 1)

  @doc """
  The end that `start` and the `DURATION` value give an event, and whether the
  value was unreadable, so that the default length stands in for it.

  `days_later` moves a timed `start` on by a number of days, on the clock of the
  zone `DTSTART` is written in.
  """
  @spec finish(start, String.t() | nil, (pos_integer() -> DateTime.t())) :: {start, boolean()}
        when start: DateTime.t() | Date.t() | nil
  def finish(nil, _duration, _days_later), do: {nil, false}

  # RFC 5545 §3.6.1: with neither DTEND nor DURATION, a DATE-TIME DTSTART
  # ends where it starts, and a DATE one takes up that whole day.
  def finish(%DateTime{} = start, nil, _days_later), do: {start, false}
  def finish(%Date{} = start, nil, _days_later), do: {Date.add(start, 1), false}

  def finish(start, duration, days_later) do
    case Duration.parse_nominal(duration) do
      {:ok, length} -> {add(start, length, days_later), false}
      {:error, _reason} -> {default_end(start), true}
    end
  end

  # RFC 5545 §3.3.6: a duration's days are nominal and its time part exact,
  # so the days move DTSTART's wall-clock time on in its own zone (`P1D`
  # across a DST change is still the same time the next day), and only then
  # the hours, minutes and seconds are added as elapsed time.
  defp add(%DateTime{} = start, {0, seconds}, _days_later), do: DateTime.add(start, seconds)
  defp add(%DateTime{}, {days, seconds}, later), do: days |> later.() |> DateTime.add(seconds)

  # An all-day event spans whole days: its time part counts in whole days too,
  # a part day rounding up (`PT48H` is two days, `P1DT12H` also two).
  defp add(%Date{} = start, {days, seconds}, _days_later),
    do: Date.add(start, max(days + div(seconds + 86_399, 86_400), 1))

  @doc """
  The length of a timed event as `{days, seconds}` when it has whole days, which
  each occurrence of a series counts on the clock for itself; `nil` for one that
  is the same everywhere.
  """
  @spec nominal(DateTime.t() | Date.t() | nil, String.t() | nil) ::
          {pos_integer(), non_neg_integer()} | nil
  def nominal(%DateTime{}, duration) when is_binary(duration) do
    case Duration.parse_nominal(duration) do
      {:ok, {days, _seconds} = length} when days > 0 -> length
      _exact_or_unreadable -> nil
    end
  end

  def nominal(_start, _duration), do: nil
end
