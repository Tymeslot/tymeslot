defmodule Tymeslot.Integrations.Video.ProviderConfigLookupTest do
  use ExUnit.Case, async: true
  @moduletag :integrations

  import Mox
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Integrations.Video.ProviderConfig
  alias Tymeslot.Integrations.Video.Providers.ProviderAdapter

  setup :verify_on_exit!

  @known [
    :custom,
    :google_meet,
    :jitsi,
    :kmeet,
    :mirotalk,
    :nextcloud_talk,
    :teams,
    :whereby,
    :zoom
  ]

  describe "the provider table" do
    test "names every known provider" do
      assert Enum.sort(ProviderConfig.known_providers()) == @known

      assert Enum.filter(
               ProviderConfig.known_providers(),
               &(ProviderConfig.display_name(&1) == "Unknown Provider")
             ) == []
    end

    test "names an unknown provider as such" do
      assert ProviderConfig.display_name(:unknown) == "Unknown Provider"
    end
  end

  # Switching a provider off stops new connections only: integrations already
  # connected to it keep their rooms working until they are disconnected.
  describe "a provider switched off in config" do
    setup do
      with_scoped_config(:tymeslot, :video_providers, %{zoom: %{enabled: false}})
    end

    test "is refused where something new starts" do
      assert {:error, :unknown} = ProviderConfig.parse("zoom")
      refute :zoom in ProviderConfig.all_providers()
    end

    test "still parses for the integrations already connected to it" do
      assert {:ok, :zoom} = ProviderConfig.parse_known("zoom")
    end
  end

  describe "ProviderAdapter.test_connection/2" do
    # This probe runs on a schedule against a self-hosted MiroTalk server the
    # customer owns, so the number of requests it costs them is part of the
    # contract.
    test "issues exactly one request to the MiroTalk server per probe" do
      config = %{api_key: "test_key", base_url: "https://mirotalk.example.com"}
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      stub(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        Agent.update(counter, &(&1 + 1))
        {:ok, %Req.Response{status: 200}}
      end)

      assert {:ok, _message} = ProviderAdapter.test_connection(:mirotalk, config)
      assert Agent.get(counter, & &1) == 1
    end

    # No HTTP expectation: a config missing its server is refused before any
    # request.
    test "refuses a MiroTalk config missing its server address" do
      assert {:error, {_tag, message}} =
               ProviderAdapter.test_connection(:mirotalk, %{api_key: "test_key"})

      assert message =~ "Base URL is required"
    end

    test "answers an unknown provider with an error" do
      assert {:error, _reason} = ProviderAdapter.test_connection(:unknown, %{})
    end
  end
end
