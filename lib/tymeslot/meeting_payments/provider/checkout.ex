defmodule Tymeslot.MeetingPayments.Provider.Checkout do
  @moduledoc """
  A checkout as its provider reports it.

  `state` is one of:

    * `:open`: it can still be paid;
    * `:processing`: the attendee has finished it, and the money has not
      arrived (a bank debit still settling);
    * `:paid`: the money is in;
    * `:expired`: it ended unpaid.

  `reference` is the one its `CheckoutRequest` carried, `payment_id` is set
  once the provider has created a payment for it, and `url` while it can be
  paid. `amount_cents` and `currency` are what it charged.
  """

  @enforce_keys [:id, :state]
  defstruct [:id, :state, :url, :reference, :payment_id, :amount_cents, :currency]

  @type state :: :open | :processing | :paid | :expired

  @type t :: %__MODULE__{
          id: String.t() | nil,
          state: state(),
          url: String.t() | nil,
          reference: String.t() | nil,
          payment_id: String.t() | nil,
          amount_cents: integer() | nil,
          currency: String.t() | nil
        }

  @doc "Whether the checkout can no longer be paid."
  @spec closed?(t()) :: boolean()
  def closed?(%__MODULE__{state: state}), do: state != :open
end
