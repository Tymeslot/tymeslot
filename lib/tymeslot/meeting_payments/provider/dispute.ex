defmodule Tymeslot.MeetingPayments.Provider.Dispute do
  @moduledoc """
  A dispute of a charge as its provider reports it.

  `outcome` is `:won` once it is settled with the money staying with the
  host, `:lost` once the disputed amount is taken back, and `nil` while it is
  live, or in a state the provider does not document: a live dispute must
  never be cleared by a replayed or mis-routed event. `status` is the
  provider's own word for it, for the logs.
  """

  defstruct [:id, :charge_id, :payment_id, :amount_cents, :reason, :status, :outcome]

  @type outcome :: :won | :lost | nil

  @type t :: %__MODULE__{
          id: String.t() | nil,
          charge_id: String.t() | nil,
          payment_id: String.t() | nil,
          amount_cents: integer() | nil,
          reason: String.t() | nil,
          status: String.t() | nil,
          outcome: outcome()
        }
end
