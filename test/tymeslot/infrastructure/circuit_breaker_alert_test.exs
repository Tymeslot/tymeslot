defmodule Tymeslot.Infrastructure.CircuitBreakerAlertTest do
  # async: false: the admin alert implementation is global application env,
  # and the telemetry handler under test is attached globally.
  use ExUnit.Case, async: false

  @moduletag :infrastructure
  @moduletag sync: [:breaker, :app_env]

  import Tymeslot.AdminAlertsCaptureHelpers

  alias Tymeslot.EmailSending.Breakers, as: SenderBreakers
  alias Tymeslot.EmailSending.Sender
  alias Tymeslot.Infrastructure.AdminAlerts.AlertTypes
  alias Tymeslot.Infrastructure.CircuitBreaker
  alias Tymeslot.Infrastructure.Metrics
  alias Tymeslot.Integrations.Shared.ProviderBreakers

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

  # Fails calls until the breaker opens. The status call is queued behind the
  # outcomes, so its reply means the opening has been handled.
  defp open(breaker, threshold, call) do
    for _attempt <- 1..threshold, do: call.(fn -> {:error, :server_error} end)
    assert %{status: :open} = CircuitBreaker.status(breaker)
  end

  # Moves the incident's start back and lets the next call through as a
  # recovery probe, which fails.
  defp fail_probe_after(breaker, minutes, call) do
    :sys.replace_state(breaker, fn state ->
      %{
        state
        | incident_started_at: DateTime.add(DateTime.utc_now(), -minutes, :minute),
          last_failure_time: state.last_failure_time - :timer.hours(1)
      }
    end)

    call.(fn -> {:error, :server_error} end)
    assert %{status: :open} = CircuitBreaker.status(breaker)
  end

  for {kind, provider} <- [calendar: :google, calendar: :outlook, video: :teams, video: :zoom] do
    test "the #{kind} breaker every #{provider} account shares alerts once it has failed for 15 minutes" do
      kind = unquote(kind)
      provider = unquote(provider)
      call = &ProviderBreakers.call(kind, provider, &1)
      threshold = ProviderBreakers.config(kind, provider).failure_threshold

      # The first call starts the test's own breaker.
      call.(fn -> :ok end)
      breaker = ProviderBreakers.name(kind, provider)

      open(breaker, threshold, call)
      fail_probe_after(breaker, 14, call)
      refute_receive {:send_alert, :circuit_breaker_open, _payload}, 100

      fail_probe_after(breaker, 15, call)
      assert_receive {:send_alert, :circuit_breaker_open, payload}
      assert payload.breaker =~ to_string(provider)
      assert payload.last_error == "server_error"
    end
  end

  # The tests above run on breakers of their own; this one is started at boot.
  test "a provider breaker started with the application waits out the 15 minutes too" do
    breaker = :calendar_breaker_google
    on_exit(fn -> CircuitBreaker.reset(breaker) end)
    call = &CircuitBreaker.call(breaker, &1)

    open(breaker, ProviderBreakers.config(:calendar, :google).failure_threshold, call)
    refute_receive {:send_alert, :circuit_breaker_open, _payload}, 100

    fail_probe_after(breaker, 15, call)
    assert_receive {:send_alert, :circuit_breaker_open, %{breaker: "calendar_breaker_google"}}
  end

  for {kind, provider} <- [calendar: :mailbox_org, calendar: :caldav, video: :mirotalk] do
    test "the #{kind} breaker of one #{provider} server never alerts" do
      kind = unquote(kind)
      provider = unquote(provider)
      host = "alerts-#{System.unique_integer([:positive])}.example.com"
      call = &ProviderBreakers.call_with_host(kind, provider, host, &1)
      threshold = ProviderBreakers.config(kind, provider).failure_threshold

      call.(fn -> :ok end)
      breaker = ProviderBreakers.name(kind, provider, host)

      open(breaker, threshold, call)
      fail_probe_after(breaker, 24 * 60, call)
      refute_receive {:send_alert, :circuit_breaker_open, _payload}, 100
    end
  end

  test "the breaker of an owner's own email account never alerts" do
    id = System.unique_integer([:positive])

    sender = %Sender{
      kind: :custom_sender,
      owner_id: id,
      settings_id: id,
      revision: 1,
      from_name: "Bookings",
      from_address: "bookings@example.com"
    }

    call = &SenderBreakers.call(sender, &1, [])
    call.(fn -> :ok end)
    breaker = SenderBreakers.name(sender)
    on_exit(fn -> stop_breaker(breaker) end)

    open(breaker, :sys.get_state(breaker).config.failure_threshold, call)
    fail_probe_after(breaker, 24 * 60, call)
    refute_receive {:send_alert, :circuit_breaker_open, _payload}, 100
  end

  defp stop_breaker(breaker) do
    if pid = GenServer.whereis(breaker) do
      DynamicSupervisor.terminate_child(
        Tymeslot.Infrastructure.DynamicCircuitBreakerSupervisor,
        pid
      )
    end
  end
end
