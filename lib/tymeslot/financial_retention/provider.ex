defmodule Tymeslot.FinancialRetention.Provider do
  @moduledoc """
  Applies financial-record retention to records a deployment keeps beyond
  Core's own, listed under `config :tymeslot, :financial_retention_providers`.

  `Tymeslot.FinancialRetention` calls every provider inside the transaction
  that covers Core's records, so a provider writes through `Tymeslot.Repo`: a
  write on another connection would survive a rollback, and could block on
  the rows that transaction holds. A raise rolls the whole run back.
  """

  @typedoc "How many rows each step touched, under names unique to the provider."
  @type counts :: %{optional(atom()) => non_neg_integer()}

  @doc """
  Unlinks a host about to be deleted from the records that must be kept, as
  of `now`. Runs before the user row is deleted, and may run more than once.
  """
  @callback anonymise_host(user_id :: integer(), now :: DateTime.t()) :: :ok

  @doc "Deletes deleted hosts' records dated before `cutoff`."
  @callback purge_before(cutoff :: DateTime.t()) :: counts()
end
