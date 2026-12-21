defmodule Tymeslot.MeetingPayments.ChargeBackfill do
  @moduledoc """
  Records the id of a booking payment's charge, which refunds need and the
  handlers of refunds and disputes look the row up by.

  A completed checkout names its payment and not the charge, which only a
  further call to the provider returns, so this is never done inside a
  transaction.
  """

  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.Providers

  @doc """
  Fetches the charge id of the provider's payment `payment_id` from the
  host's account and stores it on `payment`.

  Returns the updated payment, or `{:error, :missing_payment_intent}` when
  there is no payment id, `{:error, :charge_not_available}` when the
  provider's payment has no charge (yet), or the error from the provider or
  the update.
  """
  @spec backfill(BookingPaymentSchema.t(), String.t() | nil) ::
          {:ok, BookingPaymentSchema.t()} | {:error, term()}
  def backfill(_payment, payment_id) when not is_binary(payment_id),
    do: {:error, :missing_payment_intent}

  def backfill(payment, payment_id) do
    with {:ok, charge_id} <-
           Providers.module_for(payment).fetch_charge_id(payment_id, payment.provider_account_id),
         do: BookingPaymentQueries.update(payment, %{provider_charge_id: charge_id})
  end
end
