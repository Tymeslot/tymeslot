defmodule Tymeslot.Repo.Migrations.AddSettlingToBookingPayments do
  @moduledoc """
  Records when a booking payment was found to be settling (its checkout
  finished, the money still on its way), and when its host's account left
  while it was, which means the money goes back in full if it arrives.

  Both columns are nullable and start empty. A payment settling when this
  runs is filled in by the sweep of stale pending payments, which reads each
  one's checkout every 15 minutes.
  """

  use Ecto.Migration

  @spec change() :: any()
  def change do
    alter table(:booking_payments) do
      add(:settling_since, :utc_datetime)
      add(:refund_on_arrival_since, :utc_datetime)
    end
  end
end
