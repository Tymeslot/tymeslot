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
  Emits `[:tymeslot, :booking, :cancelled]` for a cancelled booking: a
  meeting, or one seat given up on a group meeting. A group meeting its last
  seat leaves counts once, through that seat, as `booking_created/0` counts
  each seat booked.
  """
  @spec booking_cancelled() :: :ok
  def booking_cancelled do
    :telemetry.execute([:tymeslot, :booking, :cancelled], %{count: 1}, %{})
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
