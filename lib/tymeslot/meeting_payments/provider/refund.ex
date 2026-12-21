defmodule Tymeslot.MeetingPayments.Provider.Refund do
  @moduledoc """
  A refund as its provider reports it.

  `state` is one of:

    * `:committed`: the money is on its way to the attendee, or with them.
      A refund the provider has accepted and not finished counts;
    * `:failed` or `:canceled`: it ended, and the money is with the host;
    * `:unknown`: a state the provider does not document. Nothing is
      recorded on the strength of it.

  `row_id` and `booking_payment_id` are Tymeslot's own, read back from what
  its request carried; a refund made outside Tymeslot has neither.
  `charge_refunded_cents` is the charge's refunded total, this refund
  included, or `nil` where the provider's answer does not carry it.
  """

  defstruct [
    :id,
    :charge_id,
    :payment_id,
    :amount_cents,
    :created_at,
    :row_id,
    :booking_payment_id,
    :charge_refunded_cents,
    state: :unknown
  ]

  @type state :: :committed | :failed | :canceled | :unknown

  @type t :: %__MODULE__{
          id: String.t() | nil,
          state: state(),
          charge_id: String.t() | nil,
          payment_id: String.t() | nil,
          amount_cents: integer() | nil,
          created_at: DateTime.t() | nil,
          row_id: String.t() | nil,
          booking_payment_id: String.t() | nil,
          charge_refunded_cents: integer() | nil
        }

  @doc "Whether the provider ended the refund, the money staying with the host."
  @spec ended?(t()) :: boolean()
  def ended?(%__MODULE__{state: state}), do: state in [:failed, :canceled]

  @doc """
  The failure code a row records for an ended refund, one of
  `RefundSchema.ended_by_provider_codes/0`.
  """
  @spec failure_code(t()) :: String.t()
  def failure_code(%__MODULE__{state: :failed}), do: "refund_failed"
  def failure_code(%__MODULE__{state: :canceled}), do: "refund_canceled"
end
