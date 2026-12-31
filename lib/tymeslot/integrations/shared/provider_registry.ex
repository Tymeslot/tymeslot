defmodule Tymeslot.Integrations.Shared.ProviderRegistry do
  @moduledoc """
  Generic provider registry implementation.

  This module provides a reusable registry pattern for managing different types
  of integration providers (calendar, video, etc.) with customizable behavior
  through configuration options.
  """

  @doc """
  Macro for creating provider registries with customizable behavior.

  ## Options

    * `:provider_type_name` - The name used in error messages (e.g., "provider", "video provider")
    * `:providers` - Map of provider type atoms to module names

  ## Example

      defmodule MyApp.CalendarRegistry do
        use Tymeslot.Integrations.Shared.ProviderRegistry,
          provider_type_name: "provider",
          providers: %{
            google: MyApp.GoogleProvider,
            outlook: MyApp.OutlookProvider
          }
      end
  """
  defmacro __using__(opts) do
    provider_type_name = Keyword.get(opts, :provider_type_name, "provider")
    providers = Keyword.get(opts, :providers, %{})

    quote do
      @provider_type_name unquote(provider_type_name)
      @providers unquote(providers)

      @doc """
      Returns a list of available provider types.
      """
      def list_providers do
        Map.keys(@providers)
      end

      @doc """
      Gets a provider module by type.

      Returns `{:ok, module}` if the provider exists, or `{:error, message}` if not found.
      """
      def get_provider(provider_type) do
        case Map.get(@providers, provider_type) do
          nil -> {:error, "Unknown #{@provider_type_name} type: #{provider_type}"}
          module -> {:ok, module}
        end
      end

      @doc """
      Gets a provider module by type, raising if not found.

      Returns the provider module or raises `ArgumentError` if the provider doesn't exist.
      """
      def get_provider!(provider_type) do
        case get_provider(provider_type) do
          {:ok, module} -> module
          {:error, message} -> raise ArgumentError, message
        end
      end

      # Allow specific registries to override behavior if needed
      defoverridable list_providers: 0,
                     get_provider: 1,
                     get_provider!: 1
    end
  end
end
