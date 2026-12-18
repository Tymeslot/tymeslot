defmodule Tymeslot.MeetingPayments.Provider.CheckoutRequest do
  @moduledoc """
  A checkout to open on a host's account: one line item of `quantity` at
  `unit_price_cents`, of which `application_fee_cents` is the platform's.

  `reference` names what is paid for and comes back on the `Checkout`.
  `metadata` is copied onto the payment, so that an event about the charge can
  be traced to its booking before the checkout's own event has arrived.
  `intent` is the kind and id of what is paid for, which the provider
  derives its idempotency key from. `locale` is the attendee's, in
  Tymeslot's own codes.
  """

  @enforce_keys [
    :account_id,
    :intent,
    :reference,
    :metadata,
    :product_name,
    :unit_price_cents,
    :quantity,
    :currency,
    :application_fee_cents,
    :customer_email,
    :expires_at,
    :success_url,
    :cancel_url
  ]
  defstruct @enforce_keys ++ [:locale]

  @type t :: %__MODULE__{
          account_id: String.t(),
          intent: {:checkout | :series_checkout | :seat_checkout, Ecto.UUID.t()},
          reference: String.t(),
          metadata: %{atom() => term()},
          product_name: String.t(),
          unit_price_cents: pos_integer(),
          quantity: pos_integer(),
          currency: String.t(),
          application_fee_cents: non_neg_integer(),
          customer_email: String.t() | nil,
          expires_at: DateTime.t(),
          success_url: String.t(),
          cancel_url: String.t(),
          locale: String.t() | nil
        }
end
