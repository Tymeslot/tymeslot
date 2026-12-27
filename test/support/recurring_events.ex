defmodule Tymeslot.Test.RecurringEvents do
  @moduledoc """
  The events of a calendar whose provider keeps a series as a master and gives
  each occurrence an id of its own, for the fakes of Google and Outlook
  (`Tymeslot.Test.RecurringGoogle`, `Tymeslot.Test.RecurringOutlook`).

  An event is its `:id` and `:uid`, its `:start` and `:end` in UTC, the
  `:body` it was written with, and for a series its `:recurrence` as the
  provider states it and the `:limit` that sets: `{:count, count}` or
  `{:until, last}`. Every series is daily.

  `:exceptions` are the occurrences changed on their own, by the slot the series
  puts them in. Neither provider says what becomes of them when the series'
  start moves; here they move with it, as they do in a CalDAV series.
  """

  @type event :: %{
          id: String.t(),
          uid: String.t(),
          start: DateTime.t(),
          end: DateTime.t(),
          body: map(),
          recurrence: term(),
          limit: {:count, pos_integer()} | {:until, DateTime.t()} | nil,
          exceptions: %{DateTime.t() => :cancelled | map()}
        }

  @type occurrence :: %{
          slot: DateTime.t(),
          start: DateTime.t(),
          end: DateTime.t(),
          body: map(),
          exception?: boolean()
        }

  @doc "A new event, with `fields`."
  @spec new(map()) :: event()
  def new(fields),
    do: Map.merge(%{body: %{}, recurrence: nil, limit: nil, exceptions: %{}}, fields)

  @doc "`event` with the `changes` to its fields, its exceptions moved with its start."
  @spec change(event(), map()) :: event()
  def change(event, changes) do
    changed = Map.merge(event, changes)
    moved_by = DateTime.diff(changed.start, event.start)

    exceptions =
      if changed.recurrence,
        do: Map.new(event.exceptions, &moved(&1, moved_by)),
        else: %{}

    %{changed | exceptions: exceptions}
  end

  defp moved({slot, :cancelled}, by), do: {DateTime.add(slot, by), :cancelled}

  defp moved({slot, exception}, by) do
    {DateTime.add(slot, by),
     %{
       exception
       | start: DateTime.add(exception.start, by),
         end: DateTime.add(exception.end, by)
     }}
  end

  @doc "`event` with the occurrence in `slot` changed by `changes`, or `:cancelled`."
  @spec change_occurrence(event(), DateTime.t(), :cancelled | map()) :: event()
  def change_occurrence(event, slot, :cancelled), do: put_in(event.exceptions[slot], :cancelled)

  def change_occurrence(event, slot, changes) do
    current = Map.take(occurrence(event, slot), [:start, :end, :body])
    put_in(event.exceptions[slot], Map.merge(current, changes))
  end

  @doc "The occurrence of the series `event` in `slot`, nil when it has none there."
  @spec occurrence(event(), DateTime.t()) :: occurrence() | nil
  def occurrence(event, slot),
    do: event |> occurrences() |> Enum.find(&(DateTime.compare(&1.slot, slot) == :eq))

  @doc "The occurrences of the series `event` that stand."
  @spec occurrences(event()) :: [occurrence()]
  def occurrences(event) do
    length = DateTime.diff(event.end, event.start)

    event
    |> slots()
    |> Enum.flat_map(fn slot ->
      case event.exceptions[slot] do
        :cancelled ->
          []

        nil ->
          [
            %{
              slot: slot,
              start: slot,
              end: DateTime.add(slot, length),
              body: event.body,
              exception?: false
            }
          ]

        exception ->
          [Map.merge(exception, %{slot: slot, exception?: true})]
      end
    end)
  end

  defp slots(%{start: start, limit: limit}) do
    days = Stream.iterate(start, &DateTime.add(&1, 1, :day))

    case limit do
      {:count, count} -> Enum.take(days, count)
      {:until, last} -> Enum.take_while(days, &(DateTime.compare(&1, last) != :gt))
    end
  end
end
