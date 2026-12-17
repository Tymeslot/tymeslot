defmodule Tymeslot.Bookings.Telemetry do
  @moduledoc """
  Telemetry events emitted by the booking domain, one per committed change to
  a booking, whichever path made it: the booking page, the dashboard, a
  management link, an emailed link or a calendar sync.
  """

  @doc "Emits `[:tymeslot, :booking, :created]` for a successful booking."
  @spec booking_created() :: :ok
  def booking_created do
    :telemetry.execute([:tymeslot, :booking, :created], %{count: 1}, %{})
  end

  @doc """
  Emits `[:tymeslot, :booking, :cancelled]` for a cancelled booking, once
  the cancellation has committed, counting what `booking_created/0`
  counts: a one-to-one meeting, or one seat on a group meeting. A seat
  counts once whether its booker gives it up or the host cancels the
  meeting under it (`bookings_cancelled/1`); a group meeting its last seat
  leaves counts once, through that seat.
  """
  @spec booking_cancelled() :: :ok
  def booking_cancelled do
    :telemetry.execute([:tymeslot, :booking, :cancelled], %{count: 1}, %{})
  end

  @doc """
  Emits `booking_cancelled/0` once for each of `count` bookings one
  cancellation ended together: the seats on a group meeting the host
  cancelled, or the sessions of a series cancelled at once. One event per
  booking, as the dashboard's counter counts events.
  """
  @spec bookings_cancelled(non_neg_integer()) :: :ok
  def bookings_cancelled(count) when is_integer(count) and count >= 0 do
    Enum.each(1..count//1, fn _booking -> booking_cancelled() end)
  end

  @doc """
  Emits `[:tymeslot, :booking, :rescheduled]` for a booking moved to a new
  time, with `by: :host` for a time the host chose and `by: :booker` for one
  the booker chose.
  """
  @spec booking_rescheduled(:host | :booker) :: :ok
  def booking_rescheduled(by) when by in [:host, :booker] do
    :telemetry.execute([:tymeslot, :booking, :rescheduled], %{count: 1}, %{by: by})
  end
end
