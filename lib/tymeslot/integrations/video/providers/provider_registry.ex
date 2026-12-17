defmodule Tymeslot.Integrations.Video.Providers.ProviderRegistry do
  @moduledoc """
  The one table from video provider type to provider module.

  `Tymeslot.Integrations.Video.ProviderConfig` holds what is known of each
  provider without naming its module, so that the providers and the
  integration schema can read it.

  Every lookup ignores whether the provider is currently enabled: an
  integration connected before a provider was switched off keeps working
  until it is disconnected. Only starting something new (connecting, the
  provider picker) honours the switch.
  """

  alias Tymeslot.Integrations.Video.Providers

  # Each provider's `Providers.ProviderBehaviour` implementation.
  @modules %{
    mirotalk: Providers.MiroTalkProvider,
    google_meet: Providers.GoogleMeetProvider,
    teams: Providers.TeamsProvider,
    zoom: Providers.ZoomProvider,
    kmeet: Providers.KmeetProvider,
    jitsi: Providers.JitsiProvider,
    nextcloud_talk: Providers.NextcloudTalkProvider,
    whereby: Providers.WherebyProvider,
    custom: Providers.CustomProvider
  }

  @doc "The provider module for `provider`, or `nil` for one not listed here."
  @spec get_provider_module(atom()) :: module() | nil
  def get_provider_module(provider), do: Map.get(@modules, provider)

  @doc "The provider module for `provider`, or an error naming the unknown one."
  @spec get_provider(atom()) :: {:ok, module()} | {:error, String.t()}
  def get_provider(provider) do
    case get_provider_module(provider) do
      nil -> {:error, "Unknown video provider type: #{provider}"}
      module -> {:ok, module}
    end
  end

  @doc """
  How long room creation on `provider` can wait on the network, in
  milliseconds: the `room_creation_budget_ms/0` it declares, or 0 for a
  provider that builds its room without a network call.

  Without a provider, or for one not known here, the largest budget any
  provider declares.
  """
  @spec room_creation_budget_ms(atom() | nil) :: non_neg_integer()
  def room_creation_budget_ms(provider \\ nil) do
    case get_provider_module(provider) do
      nil -> @modules |> Map.values() |> Enum.map(&declared_budget_ms/1) |> Enum.max()
      module -> declared_budget_ms(module)
    end
  end

  defp declared_budget_ms(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :room_creation_budget_ms, 0),
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      do: apply(module, :room_creation_budget_ms, []),
      else: 0
  end
end
