defmodule Tymeslot.Meetings.PackageHoldQueries do
  @moduledoc """
  Queries for the seat holds of a paid package: one `seat_holds` row per
  date, sharing a `series_id`. The rest of the table's queries are in
  `Tymeslot.Meetings.SeatHoldQueries`.

  The hold at position 1 is the lead, which the package's checkout and
  payment belong to.
  """

  import Ecto.Query

  alias Tymeslot.Clock
  alias Tymeslot.Meetings.SeatHoldSchema, as: SeatHold
  alias Tymeslot.Repo

  @doc "The holds of the series `series_id`, in date order."
  @spec list(binary()) :: [SeatHold.t()]
  def list(series_id) when is_binary(series_id), do: series_id |> ordered() |> Repo.all()

  @doc """
  As `list/1`, locking every row `FOR UPDATE` in date order, so that two
  writers of one package queue rather than deadlock. Call inside a
  transaction, with the series row locked.
  """
  @spec lock(binary()) :: [SeatHold.t()]
  def lock(series_id) when is_binary(series_id),
    do: series_id |> ordered() |> lock("FOR UPDATE") |> Repo.all()

  @doc """
  Releases every hold of the series still `held`, locking them all first
  (`lock/1`), and returns the released ones in date order; none when an
  earlier release or a conversion settled them.
  """
  @spec release(binary(), SeatHold.release_reason()) :: [SeatHold.t()]
  def release(series_id, reason) when is_binary(series_id) do
    held = series_id |> lock() |> Enum.filter(&(&1.status == :held)) |> Enum.map(& &1.id)
    now = DateTime.truncate(Clock.utc_now(), :second)

    {_count, released} =
      SeatHold
      |> where([h], h.id in ^held)
      |> select([h], h)
      |> Repo.update_all(set: [status: :released, released_reason: reason, updated_at: now])

    Enum.sort_by(released, & &1.series_position)
  end

  @doc """
  The series with a hold still `held` on the meeting `meeting_id`, in one
  order whoever asks, for a caller that releases them one after the other.
  """
  @spec series_held_on(binary()) :: [binary()]
  def series_held_on(meeting_id) when is_binary(meeting_id) do
    SeatHold
    |> where([h], h.meeting_id == ^meeting_id and h.status == :held)
    |> where([h], not is_nil(h.series_id))
    |> order_by([h], asc: h.series_id)
    |> select([h], h.series_id)
    |> Repo.all()
  end

  defp ordered(series_id) do
    SeatHold
    |> where([h], h.series_id == ^series_id)
    |> order_by([h], asc: h.series_position)
  end
end
