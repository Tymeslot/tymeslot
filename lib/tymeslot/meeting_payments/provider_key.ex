defmodule Tymeslot.MeetingPayments.ProviderKey do
  @moduledoc """
  The payment providers meeting payments know, by the key a
  `booking_payments` or `connect_accounts` row records.

  Holds the keys alone, without naming a provider's module, so the schemas
  can read it. `Tymeslot.MeetingPayments.Providers` maps a key to its module.
  """

  @keys [:stripe]

  @type t :: :stripe

  @doc "Every provider key a row may record."
  @spec all() :: [t(), ...]
  def all, do: @keys
end
