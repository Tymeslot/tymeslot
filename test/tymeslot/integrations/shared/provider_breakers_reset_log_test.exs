defmodule Tymeslot.Integrations.Shared.ProviderBreakersResetLogTest do
  @moduledoc """
  What a breaker reset logs. Callers reset after every success, so only a
  reset that closes a breaker is news.
  """

  use ExUnit.Case, async: false

  @moduletag :infrastructure
  @moduletag sync: :logger

  alias Tymeslot.Infrastructure.Logging.HostLabel
  alias Tymeslot.Integrations.Shared.ProviderBreakers
  alias Tymeslot.Test.LogCapture

  @registry Tymeslot.Infrastructure.CircuitBreakerRegistry
  @message "Circuit breaker reset"

  setup do
    # From every process: the breaker logs from its own.
    LogCapture.attach(logger_level: :debug)
    %{host: "reset-log-#{System.unique_integer([:positive])}.example.com"}
  end

  defp fail(host, times) do
    for _attempt <- 1..times do
      ProviderBreakers.call_with_host(:calendar, :caldav, host, fn -> {:provider_error, :down} end)
    end
  end

  # Answered by the breaker itself, so whatever was sent to it before has been
  # handled: failures and resets are casts.
  defp state(host) do
    %{status: status, failure_count: count} = ProviderBreakers.status(:calendar, :caldav, host)
    {status, count}
  end

  defp reset_lines do
    for %{level: :info, msg: msg, meta: meta} <- LogCapture.drain(),
        LogCapture.message_text(msg) == @message,
        do: meta
  end

  test "resetting a closed breaker clears its failure count without a line at info", %{host: host} do
    fail(host, 1)
    assert state(host) == {:closed, 1}

    assert :ok = ProviderBreakers.reset(:calendar, :caldav, host)

    assert state(host) == {:closed, 0}
    assert reset_lines() == []
  end

  test "resetting an open breaker is one line with its provider and host", %{host: host} do
    fail(host, ProviderBreakers.config(:calendar, :caldav).failure_threshold)
    assert {:open, _count} = state(host)

    assert :ok = ProviderBreakers.reset(:calendar, :caldav, host)
    assert state(host) == {:closed, 0}

    label = HostLabel.label(host)
    assert [%{service: "Calendar", provider: :caldav, host: ^label}] = reset_lines()
  end

  test "a breaker that stops before it answers does not fail the reset", %{host: host} do
    {:via, Registry, {@registry, key}} = ProviderBreakers.name(:calendar, :caldav, host)
    test_pid = self()

    spawn(fn ->
      Registry.register(@registry, key, nil)
      send(test_pid, :registered)

      receive do
        {:"$gen_call", _from, _request} -> exit(:normal)
      end
    end)

    assert_receive :registered

    assert :ok = ProviderBreakers.reset(:calendar, :caldav, host)
    assert reset_lines() == []
  end
end
