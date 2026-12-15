defmodule Tymeslot.Integrations.Calendar.Providers.ProviderRegistryTest do
  use Tymeslot.MockCase, async: true
  @moduletag :integrations

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.AppEnv
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.Providers.ProviderAdapter
  alias Tymeslot.Integrations.Calendar.Providers.ProviderRegistry

  @provider_modules %{
    caldav: Tymeslot.Integrations.Calendar.CalDAV.Provider,
    radicale: Tymeslot.Integrations.Calendar.Radicale.Provider,
    nextcloud: Tymeslot.Integrations.Calendar.Nextcloud.Provider,
    zimbra: Tymeslot.Integrations.Calendar.Zimbra.Provider,
    mailbox_org: Tymeslot.Integrations.Calendar.MailboxOrg.Provider,
    apple: Tymeslot.Integrations.Calendar.Apple.Provider,
    baikal: Tymeslot.Integrations.Calendar.Baikal.Provider,
    ics_url: Tymeslot.Integrations.Calendar.Ics.Provider,
    google: Tymeslot.Integrations.Calendar.Google.Provider,
    outlook: Tymeslot.Integrations.Calendar.Outlook.Provider,
    exchange: Tymeslot.Integrations.Calendar.Exchange.Provider,
    debug: Tymeslot.Integrations.Calendar.DebugCalendarProvider,
    demo: Tymeslot.Integrations.Calendar.DemoCalendarProvider
  }

  # The debug provider's `new/1` answers `{:error, reason}` for a config
  # without a `user_id`, as any provider may for a config it cannot use.
  describe "create_client/3 when the provider's new/1 fails" do
    test "returns the provider's error rather than wrapping it as the client" do
      assert {:error, "user_id is required for debug calendar provider"} =
               ProviderRegistry.create_client(:debug, %{}, skip_validation: true)
    end

    test "leaves the adapter with no client to build" do
      assert {:error, "user_id is required for debug calendar provider"} =
               ProviderAdapter.new_client(:debug, %{}, skip_validation: true)
    end

    test "still wraps a provider's {:ok, client}" do
      assert {:ok, %{user_id: 7}} =
               ProviderRegistry.create_client(:debug, %{user_id: 7}, skip_validation: true)
    end
  end

  describe "list_providers/0" do
    test "returns list of all registered providers" do
      providers = ProviderRegistry.list_providers()

      assert :caldav in providers
      assert :google in providers
      assert :nextcloud in providers
      assert :radicale in providers
      # Outlook may not be enabled in all environments
    end

    test "lists the development-only providers alongside the production ones" do
      providers = ProviderRegistry.list_providers()

      # list_providers/0 reports the registry's static map, so the dev-only
      # providers appear here even when the runtime toggles filter them out.
      assert :debug in providers
      assert :demo in providers
    end
  end

  describe "get_provider/1" do
    test "returns provider module for valid caldav provider" do
      assert {:ok, module} = ProviderRegistry.get_provider(:caldav)
      assert module == Tymeslot.Integrations.Calendar.CalDAV.Provider
    end

    test "returns provider module for valid google provider" do
      assert {:ok, module} = ProviderRegistry.get_provider(:google)
      assert module == Tymeslot.Integrations.Calendar.Google.Provider
    end

    test "returns provider module for valid outlook provider" do
      # :outlook is statically registered and get_provider/1 is toggle-agnostic,
      # so this resolves regardless of the runtime enable flag.
      assert ProviderRegistry.get_provider(:outlook) ==
               {:ok, Tymeslot.Integrations.Calendar.Outlook.Provider}
    end

    test "returns provider module for valid nextcloud provider" do
      assert {:ok, module} = ProviderRegistry.get_provider(:nextcloud)
      assert module == Tymeslot.Integrations.Calendar.Nextcloud.Provider
    end

    test "returns provider module for valid radicale provider" do
      assert {:ok, module} = ProviderRegistry.get_provider(:radicale)
      assert module == Tymeslot.Integrations.Calendar.Radicale.Provider
    end

    test "returns error for unknown provider" do
      assert {:error, message} = ProviderRegistry.get_provider(:unknown)

      assert message == "Unknown provider type: :unknown"
    end

    test "returns {:ok, module} for a provider that is disabled in config (toggle-agnostic)" do
      providers = AppEnv.get_env(:tymeslot, :calendar_providers)

      with_scoped_config(
        :tymeslot,
        :calendar_providers,
        Map.put(providers, :caldav, enabled: false)
      )

      assert ProviderRegistry.get_provider(:caldav) ==
               {:ok, Tymeslot.Integrations.Calendar.CalDAV.Provider}
    end
  end

  describe "get_provider!/1" do
    test "returns provider module for valid provider" do
      module = ProviderRegistry.get_provider!(:caldav)
      assert module == Tymeslot.Integrations.Calendar.CalDAV.Provider
    end

    test "raises for unknown provider" do
      assert_raise ArgumentError, fn ->
        ProviderRegistry.get_provider!(:invalid_provider)
      end
    end
  end

  describe "validate_provider/1" do
    test "validates and returns atom for valid string provider" do
      assert {:ok, :caldav} = ProviderRegistry.validate_provider("caldav")
      assert {:ok, :google} = ProviderRegistry.validate_provider("google")
      assert {:ok, :nextcloud} = ProviderRegistry.validate_provider("nextcloud")
    end

    test "validates and returns atom for valid atom provider" do
      assert {:ok, :caldav} = ProviderRegistry.validate_provider(:caldav)
      assert {:ok, :google} = ProviderRegistry.validate_provider(:google)
    end

    test "returns error for invalid provider" do
      assert {:error, message} = ProviderRegistry.validate_provider("invalid")
      assert String.contains?(message, "Invalid provider")
    end

    test "returns error for invalid provider atom" do
      assert {:error, message} = ProviderRegistry.validate_provider(:invalid)
      assert String.contains?(message, "Invalid provider")
    end
  end

  describe "ProviderConfig.all_providers_with_dev/0" do
    test "returns list of all valid provider atoms" do
      providers = ProviderConfig.all_providers_with_dev()

      assert :caldav in providers
      assert :google in providers
      assert :nextcloud in providers
      assert :radicale in providers
      # Outlook may not be enabled in all environments
    end

    test "reports only providers that are enabled at runtime" do
      valid = ProviderConfig.all_providers_with_dev()
      registered = ProviderRegistry.list_providers()

      assert valid != []

      assert Enum.all?(valid, &(&1 in registered)),
             "all_providers_with_dev/0 must be a subset of the registered providers"

      # Registered, but not enabled in the test environment.
      refute :debug in valid
    end
  end

  describe "list_providers_with_metadata/0" do
    test "returns metadata for all providers" do
      providers = ProviderRegistry.list_providers_with_metadata()

      assert length(providers) == length(ProviderRegistry.list_providers())

      # Check metadata structure
      assert provider = Enum.find(providers, fn p -> p.type == :caldav end)
      assert provider.module == Tymeslot.Integrations.Calendar.CalDAV.Provider
      assert provider.display_name == "CalDAV"

      assert %{
               base_url: %{type: :string, required: true},
               username: %{type: :string, required: true},
               password: %{type: :string, required: true}
             } = provider.config_schema
    end

    test "includes config schema for each provider" do
      providers = ProviderRegistry.list_providers_with_metadata()

      Enum.each(providers, fn provider ->
        # Each provider should have at least one field in the schema
        assert map_size(provider.config_schema) > 0
      end)
    end
  end

  describe "create_client/3" do
    # `validate_config/1` is structural only and never performs network I/O,
    # so a structurally complete config passes validation and the client is
    # built.
    @caldav_config %{
      base_url: "https://caldav.example.com",
      username: "user",
      password: "pass",
      calendar_paths: []
    }

    test "creates a client with validation for caldav" do
      assert {:ok, client} = ProviderRegistry.create_client(:caldav, @caldav_config)
      assert client.base_url == "https://caldav.example.com"
    end

    test "creates a client without validation when skip_validation is true" do
      # A config validation would reject still builds a client.
      config = %{base_url: "https://example.com"}

      assert {:error, _reason} = ProviderRegistry.create_client(:caldav, config)

      assert {:ok, client} =
               ProviderRegistry.create_client(:caldav, config, skip_validation: true)

      assert client.base_url == "https://example.com"
    end

    test "returns an error for an unknown provider" do
      assert {:error, "Unknown provider type: :unknown"} =
               ProviderRegistry.create_client(:unknown, %{})
    end

    test "returns the validation error when the config is incomplete" do
      assert {:error, reason} =
               ProviderRegistry.create_client(:caldav, %{base_url: "https://example.com"})

      assert reason =~ "Missing required fields"
      assert reason =~ "username"
    end
  end

  describe "the registry and ProviderConfig" do
    # ProviderConfig lists the providers and what is known of each; the
    # registry alone maps each to its module. A provider added to one and
    # forgotten in the other would be accepted as a row with no module to
    # run it, or run by a module no provider list offers.
    test "list the same providers, each with a module" do
      registry_types =
        ProviderRegistry.list_providers_with_metadata()
        |> Enum.map(& &1.type)
        |> Enum.sort()

      assert registry_types == Enum.sort(config_providers())

      for provider <- config_providers() do
        assert {:ok, _module} = ProviderRegistry.get_provider(provider)
      end
    end

    test "map each provider to its own module" do
      assert Map.new(config_providers(), &{&1, ProviderRegistry.get_provider_module(&1)}) ==
               @provider_modules

      for {provider, module} <- @provider_modules do
        assert ProviderRegistry.get_provider(provider) == {:ok, module}
      end
    end

    test "resolve no module for a provider neither knows" do
      assert ProviderRegistry.get_provider_module(:not_a_provider) == nil
      assert ProviderRegistry.get_provider_module("google") == nil
    end
  end

  defp config_providers do
    Enum.map(ProviderConfig.provider_constraint_list(), fn name ->
      {:ok, provider} = ProviderConfig.parse_known(name)
      provider
    end)
  end
end
