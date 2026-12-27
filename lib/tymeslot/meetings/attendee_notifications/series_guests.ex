defmodule Tymeslot.Meetings.AttendeeNotifications.SeriesGuests do
  @moduledoc """
  The guests of a series who are not on the date an edit of it was made from:
  taken off that date alone, or invited to others only.

  An edit of the whole series changes the dates they are on as well, so they
  are told of it too (`Tymeslot.Meetings.AttendeeNotifications.SeriesUpdate`).
  The record of who holds which entry (`SeriesEntries`) cannot say who they
  are by itself: a guest removed in another calendar app keeps the entries
  Tymeslot sent, and must not be invited back. Only somebody a cached date
  still lists, and who has not declined it, counts.
  """

  alias Tymeslot.Integrations.Calendar.ProviderCalendarSeriesQueries
  alias Tymeslot.Integrations.Calendar.Recurrence.Occurrence
  alias Tymeslot.Meetings.AttendeeNotifications.Recipients

  @doc """
  The addresses, trimmed and lower-cased, of the guests other cached dates of
  the series of `row` list and `row` does not. `counts?` says which of those
  dates to look at. Read them before a write drops the series' rows.
  """
  @spec on_other_dates(map(), (map() -> boolean())) :: [String.t()]
  def on_other_dates(row, counts? \\ fn _date -> true end) do
    own = MapSet.new(addresses(row))

    row
    |> series_rows()
    |> Enum.map(&{&1, attending(&1) -- MapSet.to_list(own)})
    |> Enum.filter(fn {date, absent} -> absent != [] and counts?.(date) end)
    |> Enum.flat_map(&elem(&1, 1))
    |> Enum.uniq()
  end

  defp series_rows(%{calendar_integration_id: integration_id} = row)
       when is_integer(integration_id) do
    case Occurrence.series_address(row) do
      {:ok, address} -> ProviderCalendarSeriesQueries.list_rows(integration_id, address)
      {:error, _not_a_series} -> []
    end
  end

  defp series_rows(_row), do: []

  defp attending(row) do
    declined = Recipients.excluded(row, nil)
    Enum.reject(addresses(row), &(&1 in declined))
  end

  defp addresses(row) do
    row
    |> Map.get(:attendees)
    |> List.wrap()
    |> Enum.map(&Recipients.email/1)
    |> Enum.reject(&is_nil/1)
  end
end
