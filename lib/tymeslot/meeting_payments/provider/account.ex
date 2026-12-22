defmodule Tymeslot.MeetingPayments.Provider.Account do
  @moduledoc """
  A host's account as its provider reports it: what it may do, and
  `disabled_reason`, the provider's word for why it may not.
  `details_submitted` says whether the host has finished signing up with the
  provider, before which nothing it holds back is a restriction.
  """

  alias Tymeslot.MeetingPayments.ProviderKey

  @enforce_keys [:provider, :id]
  defstruct [
    :provider,
    :id,
    :country,
    :default_currency,
    :charges_enabled,
    :payouts_enabled,
    :details_submitted,
    :disabled_reason
  ]

  @type t :: %__MODULE__{
          provider: ProviderKey.t(),
          id: String.t(),
          country: String.t() | nil,
          default_currency: String.t() | nil,
          charges_enabled: boolean() | nil,
          payouts_enabled: boolean() | nil,
          details_submitted: boolean() | nil,
          disabled_reason: String.t() | nil
        }
end
