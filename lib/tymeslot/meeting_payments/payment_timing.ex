defmodule Tymeslot.MeetingPayments.PaymentTiming do
  @moduledoc """
  How the time a payment takes to arrive fits the start of what it pays for:
  one meeting, the first session of a series, or a group seat's session.

  A bank debit or a voucher settles days after its checkout, so a checkout
  offers such slow methods only when the start is far enough away
  (`slow_methods_fit?/1`). A payment can still arrive late (a method the
  provider cannot be asked to leave out, a slower settlement than usual, a
  delayed webhook), so its completion checks the start again
  (`too_late?/1`).
  """

  alias Tymeslot.Clock

  # Longer than the slowest of the methods usually takes to settle.
  @slow_method_lead_days 14

  # Covers the time between the attendee paying just before the start and the
  # provider's event being handled.
  @start_tolerance_seconds 5 * 60

  @doc "Whether `meeting` starts late enough for a payment that takes days to settle."
  @spec slow_methods_fit?(%{:start_time => DateTime.t(), optional(any()) => any()}) :: boolean()
  def slow_methods_fit?(%{start_time: start_time}),
    do: DateTime.after?(start_time, DateTime.add(Clock.utc_now(), @slow_method_lead_days, :day))

  @doc """
  Whether `meeting` has started, by more than a short tolerance, so a payment
  completing now can no longer book it and is refunded instead.
  """
  @spec too_late?(%{:start_time => DateTime.t(), optional(any()) => any()}) :: boolean()
  def too_late?(%{start_time: start_time}) do
    latest = DateTime.add(start_time, @start_tolerance_seconds, :second)
    DateTime.after?(Clock.utc_now(), latest)
  end
end
