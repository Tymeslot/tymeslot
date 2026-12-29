defmodule Tymeslot.Integrations.Video.Providers.ProviderAdapterCircuitBreakerTest do
  @moduledoc """
  The video breaker is supervised and configured per provider, but for a long
  time nothing called it: its gauge could only ever read `:closed`. These tests
  pin the wiring itself, at the adapter every provider call goes through.
  Each test opens its own breaker (see `ProviderBreakers`).
  """

  use ExUnit.Case, async: true

  @moduletag :infrastructure

  import Mox

  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Infrastructure.CircuitBreaker
  alias Tymeslot.Integrations.Shared.ProviderBreakers
  alias Tymeslot.Integrations.Video.CircuitBreaker, as: VideoCircuitBreaker
  alias Tymeslot.Integrations.Video.ProviderConfig
  alias Tymeslot.Integrations.Video.Providers.ProviderAdapter

  # Zoom is the provider that implements both optional room callbacks, so it
  # exercises the adapter paths that reach a provider API without needing a
  # room to exist first.
  @provider :zoom

  test "the provider is configured for circuit breaking at all" do
    assert ProviderConfig.circuit_breaker_enabled?(@provider),
           "this test is meaningless if #{@provider} has no breaker configured"
  end

  test "an open circuit refuses a room update before it reaches the provider" do
    open_circuit()

    assert %{status: :open} = VideoCircuitBreaker.status(@provider)

    assert {:error, :circuit_open} =
             ProviderAdapter.update_meeting_room(@provider, "room-1", %{})
  end

  test "an open circuit refuses a room deletion before it reaches the provider" do
    open_circuit()

    assert {:error, :circuit_open} =
             ProviderAdapter.delete_meeting_room(@provider, "room-1", %{})
  end

  test "a server that keeps answering broken HTTP is left alone" do
    host = "broken-http.example.com"
    config = %{api_key: "key", base_url: "https://#{host}"}
    error = %Req.HTTPError{protocol: :http1, reason: :invalid_status_line}

    stub(HTTPClientMock, :post, fn _url, _body, _headers, _opts -> {:error, error} end)

    for _attempt <- 1..VideoCircuitBreaker.get_config(:mirotalk).failure_threshold do
      assert {:error, ^error} = ProviderAdapter.create_meeting_room(:mirotalk, config)
    end

    # Outcomes are recorded by cast, and this call is queued behind them.
    assert %{status: :open} = VideoCircuitBreaker.status(:mirotalk, host)

    assert {:error, :circuit_open} = ProviderAdapter.create_meeting_room(:mirotalk, config)
  end

  defp open_circuit do
    %{config: %{failure_threshold: threshold}} = VideoCircuitBreaker.status(@provider)

    for _attempt <- 1..threshold do
      CircuitBreaker.call(ProviderBreakers.name(:video, @provider), fn -> {:error, :induced} end,
        classify: fn _result -> :failure end
      )
    end
  end
end
