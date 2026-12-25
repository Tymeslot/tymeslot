defmodule Tymeslot.Integrations.Calendar.Recurrence.RuleGaps do
  @moduledoc """
  Tells whether `RecurrenceExpander` shows every date of a series, for a reader
  that has someone to tell when it does not.

  A rule `RRule.parse/1` cannot read (repeating hourly or more often, or
  without a `FREQ`) gives a series' first date and those it lists alone, and a
  part of a rule it does not follow (several times a day by `BYHOUR`, days
  counted by `BYYEARDAY`) is ignored.
  """

  alias Tymeslot.Integrations.Calendar.Recurrence.RRule
  alias Tymeslot.Integrations.Calendar.Recurrence.RRule.Until
  alias Tymeslot.Integrations.Calendar.RecurrenceExpander

  @short_periods %{"SECONDLY" => 1, "MINUTELY" => 60, "HOURLY" => 3_600}

  # A hundred years: a series said to last longer is taken not to be over.
  @max_seconds 100 * 366 * 86_400

  @doc """
  Why the series starting at `start` and repeating by `rrule` is shown only in
  part, or `nil` when it is shown in full or was over by `now`. `start` is in
  the series' own zone.
  """
  @spec reason(String.t(), DateTime.t() | Date.t(), DateTime.t()) :: String.t() | nil
  def reason(rrule, start, now) do
    case RRule.parse(rrule) do
      {:ok, rule} ->
        parts = for {name, value} <- rule.other, not redundant?(name, value, start), do: name

        if parts != [] and not over?(rule, rrule, start, now),
          do:
            "unsupported recurrence rule parts: #{parts |> Enum.uniq() |> Enum.sort() |> Enum.join(", ")}"

      :error ->
        if not unreadable_rule_over?(parts(rrule), start, now), do: "unsupported recurrence rule"
    end
  end

  @doc """
  `gap`, why `ICalParser` read the dates a series lists (`RDATE`) only in part,
  or `nil` when it read them in full or the last of `starts`, those it read, was
  over by `now`. A list cannot say when the dates missing from it are, so it is
  taken to be over when what was read of it is.
  """
  @spec listed_reason(String.t() | nil, [DateTime.t() | Date.t()], DateTime.t()) ::
          String.t() | nil
  def listed_reason(nil, _starts, _now), do: nil

  def listed_reason(gap, starts, now),
    do: if(not Enum.all?(starts, &passed?(&1, now)), do: gap)

  @doc """
  Whether the series starting at the first of `starts`, repeating by `rrule`
  (`nil` without a rule) and listing the rest of them, was over by `now`.
  """
  @spec ended?(String.t() | nil, [DateTime.t() | Date.t(), ...], DateTime.t()) :: boolean()
  def ended?(rrule, [start | _listed] = starts, now),
    do: Enum.all?(starts, &passed?(&1, now)) and rule_ended?(rrule, start, now)

  defp rule_ended?(rrule, _start, _now) when rrule in [nil, ""], do: true

  defp rule_ended?(rrule, start, now) do
    case RRule.parse(rrule) do
      {:ok, rule} -> over?(rule, rrule, start, now)
      :error -> unreadable_rule_over?(parts(rrule), start, now)
    end
  end

  # RFC 5545 §3.3.10 has the parts that name a time ignored for an all-day
  # series, and some programs write out the time the series starts at anyway.
  # RSCALE and SKIP (RFC 7529) are often written with their default.
  defp redundant?(name, _value, %Date{}) when name in ~w(BYHOUR BYMINUTE BYSECOND), do: true
  defp redundant?("BYHOUR", value, start), do: same_number?(value, start.hour)
  defp redundant?("BYMINUTE", value, start), do: same_number?(value, start.minute)
  defp redundant?("BYSECOND", value, start), do: same_number?(value, start.second)
  defp redundant?("RSCALE", value, _start), do: String.upcase(value) == "GREGORIAN"
  defp redundant?("SKIP", value, _start), do: String.upcase(value) == "OMIT"
  defp redundant?(_name, _value, _start), do: false

  defp same_number?(value, number), do: Integer.parse(value) == {number, ""}

  defp over?(rule, rrule, start, now) do
    until_passed?(rule.until, start, now) or
      case RecurrenceExpander.last_start(rrule, start) do
        {:ok, last} -> passed?(last, now)
        :unknown -> false
      end
  end

  defp unreadable_rule_over?(parts, start, now),
    do: until_passed?(parts["UNTIL"], start, now) or count_passed?(parts, start, now)

  defp until_passed?(until, start, now) when is_binary(until) do
    case Until.instant(until, zone(start)) do
      nil -> false
      last -> passed?(last, now)
    end
  end

  defp until_passed?(_no_until, _start, _now), do: false

  # Only a rule of nothing but a period, a step and a count says when its count
  # runs out without being followed.
  defp count_passed?(%{"COUNT" => count, "FREQ" => freq} = parts, start, now) do
    with {count, ""} <- Integer.parse(count),
         true <- Enum.all?(Map.keys(parts), &(&1 in ~w(FREQ COUNT INTERVAL WKST))),
         {interval, ""} when interval > 0 <- Integer.parse(Map.get(parts, "INTERVAL", "1")),
         period when is_integer(period) <- @short_periods[String.upcase(freq)],
         seconds when seconds in 0..@max_seconds//1 <- (count - 1) * interval * period do
      start |> as_instant() |> DateTime.add(seconds, :second) |> passed?(now)
    else
      _unknown -> false
    end
  end

  defp count_passed?(_parts, _start, _now), do: false

  defp parts(rrule) do
    for part <- String.split(String.replace_prefix(rrule, "RRULE:", ""), ";", trim: true),
        [name, value] <- [String.split(part, "=", parts: 2)],
        into: %{},
        do: {name |> String.trim() |> String.upcase(), String.trim(value)}
  end

  # A day's margin, as an occurrence may still run, and an all-day one ends in
  # its owner's zone.
  defp passed?(last, now),
    do: last |> as_instant() |> DateTime.add(1, :day) |> DateTime.before?(now)

  defp as_instant(%Date{} = date), do: DateTime.new!(date, ~T[00:00:00])
  defp as_instant(%DateTime{} = datetime), do: datetime

  defp zone(%DateTime{time_zone: zone}), do: zone
  defp zone(%Date{}), do: "Etc/UTC"
end
