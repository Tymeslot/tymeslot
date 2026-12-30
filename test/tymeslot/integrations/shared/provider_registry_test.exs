defmodule Tymeslot.Integrations.Shared.ProviderRegistryTest do
  use ExUnit.Case, async: true
  @moduletag :integrations

  defmodule MockGoogleProvider do
  end

  defmodule MockOutlookProvider do
  end

  defmodule TestRegistry do
    use Tymeslot.Integrations.Shared.ProviderRegistry,
      provider_type_name: "test provider",
      providers: %{
        google: MockGoogleProvider,
        outlook: MockOutlookProvider
      }
  end

  describe "macro-generated functions" do
    test "list_providers/0 returns all types" do
      assert Enum.sort(TestRegistry.list_providers()) == [:google, :outlook]
    end

    test "get_provider/1 returns module or error" do
      assert {:ok, MockGoogleProvider} = TestRegistry.get_provider(:google)
      assert {:error, "Unknown test provider type: invalid"} = TestRegistry.get_provider(:invalid)
    end

    test "get_provider!/1 returns module or raises" do
      assert TestRegistry.get_provider!(:google) == MockGoogleProvider
      assert_raise ArgumentError, fn -> TestRegistry.get_provider!(:invalid) end
    end
  end
end
