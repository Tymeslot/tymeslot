defmodule Tymeslot.MeetingPayments.Provider.Charge do
  @moduledoc """
  A charge whose refunds its provider reports. `refunded_cents` is its
  refunded total, and `refunds` the refunds the report carried, or `nil` when
  it carried none and they have to be listed
  (`c:Tymeslot.MeetingPayments.Provider.list_refunds/2`).
  """

  alias Tymeslot.MeetingPayments.Provider.Refund

  @enforce_keys [:charge_id]
  defstruct [:charge_id, :payment_id, :refunds, refunded_cents: 0]

  @type t :: %__MODULE__{
          charge_id: String.t(),
          payment_id: String.t() | nil,
          refunds: [Refund.t()] | nil,
          refunded_cents: non_neg_integer()
        }
end
