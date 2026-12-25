defmodule Tymeslot.CalendarGrid.IcsImport.ListedDates do
  @moduledoc """
  The dates an event of an `.ics` file lists to repeat on (`RDATE`), which an
  import writes as events of their own: no provider's write takes a list of
  dates. Part of `Tymeslot.CalendarGrid.IcsImport`.
  """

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
    case raw[:rdates] || [] do
      [] ->
        []

      listed ->
        event = moment(raw)
        exclusions = (raw[:exdates] || []) ++ slots
        dates = expand(event, @from, @to, rdates: listed, exdates: exclusions)
        dates -- made_by_rule(event, raw[:recurrence_rule], dates)
    end
  end

  defp made_by_rule(_event, rule, dates) when rule in [nil, ""] or dates == [], do: []

  # Of a rule that is not followed in full only the first start is certain: a
  # date written twice is seen and deleted, one left out is not missed.
  defp made_by_rule(%{start_time: first} = event, rule, dates) do
    case RRule.parse(rule) do
      {:ok, %RRule{other: []}} ->
        horizon = add_days(first, @followed_days)
        last = Enum.min([List.last(dates), horizon], first.__struct__)
        expand(%{event | recurrence_rule: rule}, first, last, [])

      _not_followed ->
        expand(event, @from, @to, [])
    end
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

  defp in_utc(%DateTime{} = at), do: DateTime.shift_zone!(at, "Etc/UTC")
  defp in_utc(date), do: date
end
