defmodule Tymeslot.MeetingPayments.Provider.RefundRequest do
  @moduledoc """
  A refund of `amount_cents` of a charge to ask its provider for.

  `metadata` names the payment and what it was for, and `row_id` the
  `RefundSchema` row the refund is made for; the provider keeps both, and
  gives them back on the `Refund`. `refund_application_fee?` asks for the
  platform's fee to be returned in proportion.

  `idempotency` is what makes a repeated request return the first one's
  refund: `{:attempt, row_id, key_attempt}`, from which the provider derives
  its key, or `{:key, key}` for a key sent before under exactly this request.
  """

  @enforce_keys [:charge_id, :account_id, :amount_cents, :metadata, :idempotency]
  defstruct [
    :charge_id,
    :account_id,
    :amount_cents,
    :metadata,
    :idempotency,
    :reason,
    :row_id,
    refund_application_fee?: false
  ]

  @type t :: %__MODULE__{
          charge_id: String.t(),
          account_id: String.t(),
          amount_cents: pos_integer(),
          metadata: %{atom() => term()},
          idempotency: {:attempt, Ecto.UUID.t(), pos_integer()} | {:key, String.t()},
          reason: String.t() | nil,
          row_id: Ecto.UUID.t() | nil,
          refund_application_fee?: boolean()
        }
end
