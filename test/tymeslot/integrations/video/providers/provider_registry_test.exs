defmodule Tymeslot.Integrations.Video.Providers.ProviderRegistryTest do
  use ExUnit.Case, async: true
  @moduletag :integrations

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Integrations.Video.ProviderConfig
  alias Tymeslot.Integrations.Video.Providers.GoogleMeetProvider
  alias Tymeslot.Integrations.Video.Providers.MiroTalkProvider
  alias Tymeslot.Integrations.Video.Providers.NextcloudTalkProvider
  alias Tymeslot.Integrations.Video.Providers.ProviderRegistry
  alias Tymeslot.Integrations.Video.Providers.TeamsProvider
  alias Tymeslot.Integrations.Video.Providers.ZoomProvider

  describe "get_provider/1" do
    test "answers a loadable module with a config schema for every known provider" do
      # kMeet has a fixed host and nothing for the user to configure.
      zero_config = [:kmeet]

      incomplete =
        Enum.reject(ProviderConfig.known_providers(), fn provider ->
          {:ok, module} = ProviderRegistry.get_provider(provider)

          Code.ensure_loaded?(module) and
            (provider in zero_config or map_size(module.config_schema()) > 0)
        end)

      assert incomplete == []
    end

    test "answers an unknown provider with an error" do
      assert {:error, "Unknown video provider type: unknown"} =
               ProviderRegistry.get_provider(:unknown)
    end

    # Switching a provider off stops new connections only: integrations already
    # connected to it keep their rooms working until they are disconnected.
    test "still resolves a provider switched off in config" do
      with_scoped_config(:tymeslot, :video_providers, %{zoom: %{enabled: false}})

      refute :zoom in ProviderConfig.all_providers()
      assert {:ok, ZoomProvider} = ProviderRegistry.get_provider(:zoom)
    end
  end

  describe "room_creation_budget_ms/1" do
    test "answers the budget the provider itself declares" do
      for {provider, module} <- [
            google_meet: GoogleMeetProvider,
            mirotalk: MiroTalkProvider,
            nextcloud_talk: NextcloudTalkProvider,
            teams: TeamsProvider,
            zoom: ZoomProvider
          ] do
        assert ProviderRegistry.room_creation_budget_ms(provider) ==
                 module.room_creation_budget_ms()
      end
    end

    test "answers nothing to wait for on providers that build their link without a network call" do
      for provider <- [:custom, :jitsi, :kmeet] do
        assert ProviderRegistry.room_creation_budget_ms(provider) == 0
      end
    end

    test "answers the largest declared budget without a provider, or for an unknown one" do
      largest =
        Enum.max(
          Enum.map(ProviderConfig.known_providers(), &ProviderRegistry.room_creation_budget_ms/1)
        )

      assert ProviderRegistry.room_creation_budget_ms() == largest
      assert ProviderRegistry.room_creation_budget_ms(:unknown) == largest
    end

    test "a provider's own budget can be well below the largest" do
      assert ProviderRegistry.room_creation_budget_ms(:nextcloud_talk) <
               ProviderRegistry.room_creation_budget_ms()
    end
  end
end
