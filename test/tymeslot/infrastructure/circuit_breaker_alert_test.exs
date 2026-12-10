defmodule Tymeslot.Infrastructure.CircuitBreakerAlertTest do
  # async: false: the admin alert implementation is global application env,
  # and the telemetry handler under test is attached globally.
  use ExUnit.Case, async: false

  @moduletag :infrastructure
  @moduletag sync: [:breaker, :app_env]

  import Tymeslot.AdminAlertsCaptureHelpers

  alias Tymeslot.Infrastructure.AdminAlerts.AlertTypes
  alias Tymeslot.Infrastructure.CircuitBreaker
  alias Tymeslot.Infrastructure.Metrics

  setup :capture_admin_alerts

  setup do
    # Another test module detaches the application's handlers when it
    # finishes, so attach them here rather than rely on boot having done so.
    Metrics.setup_handlers()
    :ok
  end

  defp start_breaker(name) do
    start_supervised!(
      {CircuitBreaker,
       name: name, config: %{failure_threshold: 2, recovery_timeout: 0, half_open_requests: 1}}
    )

    name
  end

  defp fail(name, reason \\ :timeout),
    do: CircuitBreaker.call(name, fn -> {:error, reason} end)

  test "opening a breaker raises one alert naming it, its failure count and last error" do
    name = start_breaker(:alert_test_breaker)

    fail(name, :econnrefused)
    refute_receive {:send_alert, :circuit_breaker_open, _payload}, 50

    fail(name, {:http_error, 503, "Service Unavailable, key=sk_live_secret"})

    assert_receive {:send_alert, :circuit_breaker_open, payload}
    assert payload.breaker == "alert_test_breaker"
    assert payload.old_state == :closed
    assert payload.failure_count == 2
    assert payload.last_error == "HTTP 503"
    refute inspect(payload) =~ "sk_live_secret"

    assert AlertTypes.format_message(:circuit_breaker_open, payload) =~ "alert_test_breaker"
    refute_receive {:send_alert, :circuit_breaker_open, _payload}, 50
  end

  test "the alert names the transport failure behind a calendar client's :network_error" do
    name = start_breaker(:alert_dns_breaker)

    dns_failure = fn ->
      {:error, :network_error, "Network error: %Req.TransportError{reason: :nxdomain}"}
    end

    CircuitBreaker.call(name, dns_failure)
    CircuitBreaker.call(name, dns_failure)

    assert_receive {:send_alert, :circuit_breaker_open, payload}

    assert AlertTypes.format_message(:circuit_breaker_open, payload) ==
             "Circuit breaker alert_dns_breaker opened after 2 failures (last error: network_error (nxdomain))"
  end

  test "reopening the breaker within the hour raises an alert that deduplicates with the first" do
    name = start_breaker(:alert_reopen_breaker)

    fail(name)
    fail(name)
    assert_receive {:send_alert, :circuit_breaker_open, first}

    # recovery_timeout 0: the next call is a half-open probe; its failure
    # reopens the circuit.
    fail(name)
    assert_receive {:send_alert, :circuit_breaker_open, second}

    assert second.old_state == :half_open

    assert AlertTypes.dedup_key(:circuit_breaker_open, first) ==
             AlertTypes.dedup_key(:circuit_breaker_open, second)
  end

  test "a failed probe keeps the incident's start, and closing or a reset ends the incident" do
    name = start_breaker(:alert_incident_breaker)

    fail(name)
    fail(name)
    assert_receive {:send_alert, :circuit_breaker_open, opened}
    assert {:ok, _at, 0} = DateTime.from_iso8601(opened.incident_started_at)

    fail(name)
    assert_receive {:send_alert, :circuit_breaker_open, reopened}
    assert reopened.incident_started_at == opened.incident_started_at

    assert {:ok, :fine} = CircuitBreaker.call(name, fn -> {:ok, :fine} end)
    fail(name)
    fail(name)
    assert_receive {:send_alert, :circuit_breaker_open, after_close}
    assert after_close.old_state == :closed
    refute after_close.incident_started_at == opened.incident_started_at

    CircuitBreaker.reset(name)
    fail(name)
    fail(name)
    assert_receive {:send_alert, :circuit_breaker_open, after_reset}
    assert after_reset.old_state == :closed
    refute after_reset.incident_started_at == after_close.incident_started_at
  end

  test "a breaker closing or going half-open raises no alert" do
    name = start_breaker(:alert_close_breaker)

    fail(name)
    fail(name)
    assert_receive {:send_alert, :circuit_breaker_open, _payload}

    assert {:ok, :fine} = CircuitBreaker.call(name, fn -> {:ok, :fine} end)
    assert %{status: :closed} = CircuitBreaker.status(name)
    refute_receive {:send_alert, _type, _payload}, 100
  end
end
