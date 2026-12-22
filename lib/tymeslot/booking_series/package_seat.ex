defmodule Tymeslot.BookingSeries.PackageSeat do
  @moduledoc """
  Whether a seat is one date of a booked package.

  The dates of a package are bought together, so its booker can give them up
  only together (`Tymeslot.BookingSeries.Cancel`): one of them is neither
  cancelled nor moved by its own seat link, and what is sent about it links
  to the page of the whole package instead
  (`Tymeslot.Meetings.MeetingLinks.series_url/2`).
  """

  alias Tymeslot.BookingSeries.SeriesQueries
  alias Tymeslot.BookingSeries.SeriesSchema
  alias Tymeslot.Meetings.ParticipantSchema, as: Participant

  @doc """
  The package `seat` belongs to, nil for any other seat. Read from the
  seat's series where that is loaded, and never queried for a seat outside a
  series.
  """
  @spec package(Participant.t()) :: SeriesSchema.t() | nil
  def package(%Participant{series_id: nil}), do: nil
  def package(%Participant{series: %SeriesSchema{} = series}), do: if_package(series)

  def package(%Participant{series_id: series_id}) do
    case SeriesQueries.get(series_id) do
      {:ok, series} -> if_package(series)
      {:error, :not_found} -> nil
    end
  end

  defp if_package(%SeriesSchema{mode: :package} = series), do: series
  defp if_package(%SeriesSchema{}), do: nil

  @doc "Refuses a booker's change to `seat` alone when it is a date of a package."
  @spec check_separate(Participant.t()) :: :ok | {:error, :part_of_package}
  def check_separate(%Participant{} = seat),
    do: if(package(seat), do: {:error, :part_of_package}, else: :ok)
end
