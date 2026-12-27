defmodule Tymeslot.CalendarGrid.IcsImport.ListedDates do
  @moduledoc """
  The dates an event of an `.ics` file lists to repeat on (`RDATE`), which an
  import writes as events of their own: no provider's write takes a list of
  dates. Part of `Tymeslot.CalendarGrid.IcsImport`.
  """

  alias Tymeslot.CalendarGrid.IcsImport.RuleCost
  alias Tymeslot.Integrations.Calendar.ICalNormaliser.Expansion
  alias Tymeslot.Integrations.Calendar.Recurrence.RRule
  alias Tymeslot.Integrations.Calendar.RecurrenceExpander

  @type start :: Date.t() | DateTime.t()

  # Only the dates listed are read, however far apart, so every one is taken.
  @from ~U[0000-01-01 00:00:00Z]
  @to ~U[9999-12-31 23:59:59Z]

  # How far from the first start a rule is followed, a hundred years or so, to
  # tell which of the listed dates it makes: a file may list one in the year 9999.
  @followed_days 36_600

  @doc """
  The starts to write as single events for `raw`, but for those it excludes and
  those in `slots`, which overrides replace; none for an event that lists no
  dates. With a repeat rule they are only those the rule does not make: its
  series brings the others, the event's own start among them.

  They come in the form of the event's start: dates for an all-day event, UTC
  instants for a timed one.
  """
  @spec starts(map(), [start()]) :: [start()]
  def starts(raw, slots) do
    dates = dates(raw, slots)
    dates -- made_by_rule(raw, dates)
  end

  @doc "At most what `starts/2` costs for `raw`, in the starts of `RuleCost.starts/3`."
  @spec cost(map()) :: non_neg_integer()
  def cost(raw) do
    case {dates(raw, []), rule(raw)} do
      {[_first | _rest] = dates, %RRule{} = rule} ->
        for {from, to} <- stretches(rule, moment(raw).start_time, dates), reduce: 0 do
          total -> total + RuleCost.starts(rule, from, to)
        end

      _nothing_to_follow ->
        0
    end
  end

  defp dates(raw, slots) do
    case raw[:rdates] || [] do
      [] ->
        []

      listed ->
        exclusions = (raw[:exdates] || []) ++ slots
        expand(moment(raw), @from, @to, rdates: listed, exdates: exclusions)
    end
  end

  defp made_by_rule(_raw, []), do: []

  defp made_by_rule(raw, dates) do
    event = moment(raw)

    case rule(raw) do
      nil ->
        []

      # Of a rule that is not followed in full only the first start is certain: a
      # date written twice is seen and deleted, one left out is not missed.
      :not_followed ->
        expand(event, @from, @to, [])

      rule ->
        event = %{event | recurrence_rule: raw.recurrence_rule}

        rule
        |> stretches(event.start_time, dates)
        |> Enum.flat_map(fn {from, to} -> expand(event, from, to, []) end)
    end
  end

  defp rule(raw) do
    case raw[:recurrence_rule] do
      blank when blank in [nil, ""] -> nil
      rule -> followed_rule(RRule.parse(rule))
    end
  end

  defp followed_rule({:ok, %RRule{other: []} = rule}), do: rule
  defp followed_rule(_not_followed), do: :not_followed

  # The stretches of time to follow `rule` over to find which of `dates` it
  # makes. A `COUNT` is only right counted from the first start; any other rule
  # is followed around the dates alone, however far apart they are.
  defp stretches(rule, first, dates) do
    horizon = add_days(first, @followed_days)

    case Enum.reject(dates, &after?(&1, horizon)) do
      [] -> []
      near when is_integer(rule.count) -> [{first, List.last(near)}]
      near -> join(near, RuleCost.worth_joining_days(rule))
    end
  end

  defp join([first | dates], within) do
    Enum.reduce(dates, [{first, first}], fn date, [{from, to} | done] ->
      if RuleCost.days(to, date) <= within,
        do: [{from, date} | done],
        else: [{date, date}, {from, to} | done]
    end)
  end

  # The event as a moment at its start, in its own zone, without its rule.
  defp moment(raw) do
    first = Expansion.in_event_zone(raw.start_time, raw[:timezone])
    %{start_time: first, end_time: first, recurrence_rule: nil}
  end

  defp expand(event, from, to, opts) do
    for %{start_time: start} <- RecurrenceExpander.expand(event, from, to, opts),
        do: in_utc(start)
  end

  defp add_days(%Date{} = date, days), do: Date.add(date, days)
  defp add_days(%DateTime{} = at, days), do: DateTime.add(at, days, :day)

  defp after?(%Date{} = a, b), do: Date.after?(a, b)
  defp after?(%DateTime{} = a, b), do: DateTime.after?(a, b)

  defp in_utc(%DateTime{} = at), do: DateTime.shift_zone!(at, "Etc/UTC")
  defp in_utc(date), do: date
end
