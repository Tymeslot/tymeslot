defmodule Tymeslot.MeetingPayments.Provider.Event do
  @moduledoc """
  Something a provider reports about a payment, as the handlers in
  `Tymeslot.MeetingPayments.Webhooks` take it: a delivered webhook, verified
  and translated by the provider, or a checkout read back by polling
  (`CheckoutReconciliation`).

  `id` is what a payment records as the last event applied, so a replay is
  recognised. `type` is the name its handler is known by in telemetry; which
  handler gets the event says what it means. `sent_as` is the name the
  provider delivered it under, where that may differ. `account_id` is
  the account the provider says the event came from, and only a payment
  charged on it is ever touched (`Webhooks.PaymentLookup`).
  """

  alias Tymeslot.MeetingPayments.Provider.Charge
  alias Tymeslot.MeetingPayments.Provider.Checkout
  alias Tymeslot.MeetingPayments.Provider.Dispute
  alias Tymeslot.MeetingPayments.Provider.Refund
  alias Tymeslot.MeetingPayments.ProviderKey

  @enforce_keys [:provider, :id, :type, :account_id, :object]
  defstruct @enforce_keys ++ [:sent_as]

  @type t(object) :: %__MODULE__{
          provider: ProviderKey.t(),
          id: String.t(),
          type: String.t(),
          account_id: String.t() | nil,
          object: object,
          sent_as: String.t() | nil
        }

  @type t :: t(Checkout.t() | Charge.t() | Refund.t() | Dispute.t())

  @doc "The name to look the event up by at its provider."
  @spec name(t()) :: String.t()
  def name(%__MODULE__{sent_as: nil, type: type}), do: type
  def name(%__MODULE__{sent_as: name}), do: name
end
