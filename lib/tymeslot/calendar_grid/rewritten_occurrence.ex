defmodule Tymeslot.CalendarGrid.RewrittenOccurrence do
  @moduledoc """
  Finds an occurrence somebody is still looking at after a write to its whole
  series dropped the series' cached rows (`Tymeslot.CalendarGrid.SeriesEdit`).

  The sync that brings the series back caches its occurrences as new rows, and
  under new uids where the write moved them or gave them a series of their own.
  The uid the occurrence had finds nothing then, or worse another date: once a
  daily series moved by a day, it is the uid of the date after. So the
  occurrence is looked for by what it shows, the one its series has at its
  start.
  """

  alias Tymeslot.Integrations.Calendar.ProviderCalendarSeriesQueries
  alias Tymeslot.Integrations.Calendar.Recurrence.Occurrence

  @doc """
  Where `event`, the event as it was last shown, is cached now:

    * `:kept` - in the row it was read from, or it is of no series that is
      written as a whole.
    * `{:ok, row}` - in another one.
    * `:gone` - nowhere, until a sync brings its series back.
    * `:lost` - nowhere, though its series is back: the event was moved, taken out
      of the series or split off with a part of it by somebody else, and nothing
      says which row it is now.

  The series is the one a write to it left the event in (`:written_series`), or
  the one the event names.
  """
  @spec find(map()) :: :kept | {:ok, map()} | :gone | :lost
  def find(%{calendar_integration_id: integration_id, id: id} = event) do
    case address(event, Map.get(event, :written_series)) do
      {:ok, address} ->
        rows = ProviderCalendarSeriesQueries.list_rows(integration_id, address)

        cond do
          Enum.any?(rows, &(&1.id == id)) -> :kept
          row = Enum.find(rows, &same_start?(&1, event)) -> {:ok, row}
          rows == [] -> :gone
          true -> :lost
        end

      {:error, _of_no_series} ->
        :kept
    end
  end

  def find(_not_cached), do: :kept

  defp address(event, nil), do: Occurrence.series_address(event)
  defp address(_event, written_series), do: {:ok, written_series}

  defp same_start?(%{all_day: true, start_date: %Date{} = a}, %{
         all_day: true,
         start_date: %Date{} = b
       }),
       do: Date.compare(a, b) == :eq

  defp same_start?(%{all_day: false, start_at: %DateTime{} = a}, %{
         all_day: false,
         start_at: %DateTime{} = b
       }),
       do: DateTime.compare(a, b) == :eq

  defp same_start?(_row, _event), do: false
end
