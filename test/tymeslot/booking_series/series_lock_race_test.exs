defmodule Tymeslot.BookingSeries.SeriesLockRaceTest do
  @moduledoc """
  Two changes to one series at once, on real connections staged by
  `Tymeslot.Test.RaceConductor` (see its moduledoc for why the module is
  synchronous and why `on_exit` deletes what it committed).
  """

  use Tymeslot.DataCase, async: false

  @moduletag :bookings
  @moduletag :integration
  @moduletag sync: :sandbox

  import Ecto.Query, only: [from: 2]
  import Tymeslot.Test.RaceConductor, only: [lock_of: 1, overlapping: 3, unboxed: 1]

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.BookingSeries.SeriesQueries
  alias Tymeslot.BookingSeries.SeriesSchema
  alias Tymeslot.Test.RaceConductor

  setup do
    series = unboxed(fn -> insert(:booking_series) end)

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete_all(from(s in SeriesSchema, where: s.id == ^series.id))
        Repo.delete_all(from(u in UserSchema, where: u.id == ^series.organizer_user_id))
      end)
    end)

    RaceConductor.attach_parking()
    %{series: series}
  end

  test "lock/1 waits for the change that holds the series, and reads what it left", ctx do
    cancel = fn ->
      Repo.transaction(fn ->
        ctx.series
        |> SeriesQueries.lock()
        |> SeriesSchema.cancel_changeset(DateTime.utc_now())
        |> Repo.update!()
      end)
    end

    # From the series as read before the cancellation, as a caller holds it.
    lock = fn -> Repo.transaction(fn -> SeriesQueries.lock(ctx.series) end) end

    assert {{:ok, %{cancelled_at: %DateTime{} = cancelled_at}}, {:ok, locked}} =
             overlapping(cancel, lock_of("booking_series"), lock)

    assert locked.id == ctx.series.id
    assert locked.cancelled_at == cancelled_at
  end
end
