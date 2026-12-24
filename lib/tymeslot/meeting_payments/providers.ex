defmodule Tymeslot.MeetingPayments.Providers do
  @moduledoc """
  The one table from payment provider key to provider module
  (`Tymeslot.MeetingPayments.Provider`).

  A payment and an account each record the provider they belong to, and are
  settled with it for as long as they exist.
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.MeetingPayments.ProviderKey
  alias Tymeslot.MeetingPayments.Providers.Stripe

  @doc """
  The provider module of `key`, or of the booking payment or account that
  records it. Raises `KeyError` for a key with no module.
  """
  @spec module_for(ProviderKey.t() | %{:provider => ProviderKey.t(), optional(any()) => any()}) ::
          module()
  def module_for(%{provider: key}), do: module_for(key)
  def module_for(key) when is_atom(key), do: Map.fetch!(modules(), key)

  @doc "Whether this deployment can reach any provider at all."
  @spec any_configured?() :: boolean()
  def any_configured?, do: Enum.any?(modules(), fn {_key, module} -> module.configured?() end)

  # A function rather than a module attribute, so this module is not a
  # compile-time dependant of every provider.
  defp modules, do: AppEnv.get_env(:tymeslot, :meeting_payment_providers, %{stripe: Stripe})
end
