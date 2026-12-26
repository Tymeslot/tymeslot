defmodule Tymeslot.Integrations.Shared.ProviderBreakersTest do
  use ExUnit.Case, async: true

  @moduletag :infrastructure

  import ExUnit.CaptureLog

  alias Tymeslot.Infrastructure.CircuitBreaker
  alias Tymeslot.Infrastructure.Logging.Redactor
  alias Tymeslot.Integrations.Calendar.CalDAV
  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Integrations.Shared.ProviderBreakers
  alias Tymeslot.Integrations.Video.CircuitBreaker, as: VideoCircuitBreaker
  alias Tymeslot.Test.LogCapture

  @registry Tymeslot.Infrastructure.CircuitBreakerRegistry

  # A self-hosted and an OAuth provider of each kind.
  @kinds [
    calendar: %{host_provider: :caldav, oauth_provider: :google},
    video: %{host_provider: :mirotalk, oauth_provider: :teams}
  ]

  defp unique_host, do: "breakers-#{System.unique_integer([:positive])}.example.com"

  defp trip(kind, provider, host) do
    for _attempt <- 1..ProviderBreakers.config(kind, provider).failure_threshold do
      ProviderBreakers.call_with_host(kind, provider, host, fn -> {:provider_error, :down} end)
    end

    # Outcomes are recorded by cast; a call to the same breaker is queued
    # behind them, so its reply means every failure has been counted.
    ProviderBreakers.status(kind, provider, host)
  end

  for {kind, %{host_provider: host_provider, oauth_provider: oauth_provider}} <- @kinds do
    @kind kind
    @host_provider host_provider
    @oauth_provider oauth_provider

    describe "#{kind} breakers" do
      test "run a call through the provider breaker and return its result" do
        assert {:ok, 42} = ProviderBreakers.call(@kind, @oauth_provider, fn -> {:ok, 42} end)
        assert :ok = ProviderBreakers.call(@kind, @oauth_provider, fn -> :ok end)
      end

      test "translate a provider error and log it" do
        log =
          capture_log(fn ->
            assert {:error, :api_timeout} =
                     ProviderBreakers.call(@kind, @oauth_provider, fn ->
                       {:provider_error, :api_timeout}
                     end)
          end)

        assert log =~ "Operation failed"
      end

      test "refuse a provider that has no breaker" do
        assert {:error, {:invalid_provider, :nope}} =
                 ProviderBreakers.call(@kind, :nope, fn -> {:ok, :ran} end)

        assert {:error, {:invalid_provider, :nope}} = ProviderBreakers.status(@kind, :nope)
        assert {:error, {:invalid_provider, :nope}} = ProviderBreakers.reset(@kind, :nope)
      end

      test "open a host breaker without touching the provider breaker or another host" do
        host = unique_host()
        other_host = unique_host()

        assert %{status: :open} = trip(@kind, @host_provider, host)

        log =
          capture_log(fn ->
            assert {:error, :circuit_open} =
                     ProviderBreakers.with_breaker(@kind, @host_provider, [host: host], fn ->
                       {:ok, :ran}
                     end)
          end)

        assert log =~ "Host circuit breaker open"

        assert {:ok, :ran} =
                 ProviderBreakers.with_breaker(@kind, @host_provider, [host: other_host], fn ->
                   {:ok, :ran}
                 end)

        refute match?(%{status: :open}, ProviderBreakers.status(@kind, @host_provider))
      end

      test "status and reset read the breaker a call to the base URL trips" do
        host = unique_host()
        base_url = "https://#{String.upcase(host)}/dav/"

        trip(@kind, @host_provider, host)

        breaker_host = ProviderBreakers.host_from_base_url(base_url)
        assert %{status: :open} = ProviderBreakers.status(@kind, @host_provider, breaker_host)

        assert :ok = ProviderBreakers.reset(@kind, @host_provider, breaker_host)
        assert %{status: :closed} = ProviderBreakers.status(@kind, @host_provider, host)
      end

      test "report a tripped breaker by kind and provider, never by its host" do
        host = unique_host()
        id = {:breaker_labels, make_ref()}
        parent = self()

        :telemetry.attach(
          id,
          [:tymeslot, :circuit_breaker, :state_change],
          fn _event, _measurements, metadata, _config ->
            if inspect(metadata.breaker) =~ host, do: send(parent, {:state_change, metadata})
          end,
          nil
        )

        on_exit(fn -> :telemetry.detach(id) end)

        trip(@kind, @host_provider, host)

        assert_receive {:state_change, metadata}

        assert %{kind: @kind, provider: @host_provider, old_state: :closed, new_state: :open} =
                 metadata
      end

      test "report a host breaker that was never started as not found" do
        assert {:error, :breaker_not_found} =
                 ProviderBreakers.status(@kind, @host_provider, unique_host())
      end
    end
  end

  describe "refusing?/3" do
    for kind <- [:calendar, :video] do
      @kind kind
      @host_provider if kind == :calendar, do: :caldav, else: :mirotalk

      test "#{kind}: a missing breaker refuses nothing" do
        refute ProviderBreakers.refusing?(@kind, @host_provider, unique_host())
        refute ProviderBreakers.refusing?(@kind, :nope)
      end

      test "#{kind}: an open breaker refuses until its recovery time has passed" do
        host = unique_host()

        assert %{status: :open} = trip(@kind, @host_provider, host)
        assert ProviderBreakers.refusing?(@kind, @host_provider, host)

        :sys.replace_state(
          ProviderBreakers.name(@kind, @host_provider, host),
          &%{&1 | last_failure_time: System.monotonic_time(:millisecond) - :timer.hours(1)}
        )

        assert %{status: :open} = ProviderBreakers.status(@kind, @host_provider, host)
        refute ProviderBreakers.refusing?(@kind, @host_provider, host)
      end
    end

    test "the video wrapper delegates" do
      host = unique_host()
      trip(:video, :mirotalk, host)

      assert VideoCircuitBreaker.refusing?(:mirotalk, host)
      refute VideoCircuitBreaker.refusing?(:mirotalk, unique_host())
    end
  end

  describe "host breaker names" do
    test "hosts differing only in punctuation get distinct breakers" do
      suffix = System.unique_integer([:positive])
      dashed = "cal.a-b-#{suffix}.example"
      dotted = "cal.a.b-#{suffix}.example"

      assert %{status: :open} = trip(:calendar, :caldav, dashed)

      assert {:ok, :ran} =
               ProviderBreakers.call_with_host(:calendar, :caldav, dotted, fn -> {:ok, :ran} end)
    end

    test "a host's case does not split its breaker" do
      host = unique_host()
      trip(:calendar, :caldav, String.upcase(host))

      assert {:error, :circuit_open} =
               ProviderBreakers.call_with_host(:calendar, :caldav, host, fn -> {:ok, :ran} end)
    end

    test "the same host of another kind or provider is a separate breaker" do
      host = unique_host()
      trip(:calendar, :caldav, host)

      assert {:ok, :ran} =
               ProviderBreakers.call_with_host(:calendar, :nextcloud, host, fn -> {:ok, :ran} end)

      assert {:ok, :ran} =
               ProviderBreakers.call_with_host(:video, :mirotalk, host, fn -> {:ok, :ran} end)
    end
  end

  describe "log lines of a host breaker" do
    # Captured from every process: the breaker logs from its own. The host is
    # this test's alone, so no other test's line can carry it.
    test "carry the host's fingerprint, never the host" do
      LogCapture.attach()
      host = unique_host()
      fingerprint = Redactor.fingerprint(host)

      trip(:calendar, :caldav, host)

      assert {:error, :circuit_open} =
               ProviderBreakers.call_with_host(:calendar, :caldav, host, fn -> {:ok, :ran} end)

      # Answered after the breaker has logged its opening.
      ProviderBreakers.status(:calendar, :caldav, host)
      lines = LogCapture.drain()

      assert Enum.filter(lines, &(LogCapture.dump(&1) =~ host)) == []

      named = for line <- lines, LogCapture.dump(line) =~ fingerprint, do: line
      messages = Enum.map(named, &LogCapture.message_text(&1.msg))

      for message <- [
            "Host operation failed",
            "Host circuit breaker open",
            "Circuit breaker opening - threshold exceeded",
            "Circuit breaker state changed"
          ] do
        assert message in messages
      end
    end

    test "leave the host out of the exit of a breaker that died" do
      host = unique_host()
      {:via, Registry, {@registry, key}} = ProviderBreakers.name(:calendar, :caldav, host)
      test_pid = self()

      spawn(fn ->
        {:ok, _pid} = Registry.register(@registry, key, nil)
        send(test_pid, :registered)

        receive do
          {:"$gen_call", _from, _request} -> exit(:boom)
        end
      end)

      assert_receive :registered
      LogCapture.attach(scope: :test)

      assert {:error, :circuit_breaker_error} =
               ProviderBreakers.call_with_host(:calendar, :caldav, host, fn -> {:ok, :ran} end)

      event = LogCapture.await_log("Host circuit breaker error")
      assert event.meta.error == ":boom"
      assert event.meta.host == Redactor.fingerprint(host)
    end
  end

  describe "host_from_base_url/1" do
    test "takes the host of a URL and nothing from anything else" do
      assert ProviderBreakers.host_from_base_url("https://dav.example.com:8443/x") ==
               "dav.example.com"

      assert ProviderBreakers.host_from_base_url("not a url") == nil
      assert ProviderBreakers.host_from_base_url(nil) == nil
    end
  end

  describe "a breaker that dies mid-call" do
    test "returns an error instead of exiting the caller" do
      host = unique_host()
      {:via, Registry, {@registry, key}} = ProviderBreakers.name(:calendar, :caldav, host)
      test_pid = self()

      # A process registered under the breaker's name that exits on the call,
      # as a breaker idling out between the lookup and the call would.
      spawn(fn ->
        Registry.register(@registry, key, nil)
        send(test_pid, :registered)

        receive do
          {:"$gen_call", _from, _request} -> exit(:simulated_crash)
        end
      end)

      assert_receive :registered

      capture_log(fn ->
        assert {:error, :circuit_breaker_error} =
                 ProviderBreakers.call_with_host(:calendar, :caldav, host, fn -> {:ok, :ran} end)
      end)
    end
  end

  describe "a test's own breakers" do
    # Runs `fun` in a process outside this test's tree, so in another scope,
    # as another test's process would be, and returns its result once that
    # process has exited.
    defp in_another_scope(fun) do
      test_pid = self()
      {pid, ref} = spawn_monitor(fn -> send(test_pid, {:other_scope, fun.()}) end)
      assert_receive {:other_scope, result}
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      result
    end

    defp trip(kind, provider) do
      %{config: %{failure_threshold: threshold}} = ProviderBreakers.status(kind, provider)

      for _attempt <- 1..threshold do
        CircuitBreaker.call(ProviderBreakers.name(kind, provider), fn -> {:error, :induced} end,
          classify: fn _result -> :failure end
        )
      end

      ProviderBreakers.status(kind, provider)
    end

    test "another test opening a provider's breaker leaves this test's closed" do
      assert %{status: :open} = in_another_scope(fn -> trip(:video, :zoom) end)

      assert %{status: :closed} = ProviderBreakers.status(:video, :zoom)
      assert ProviderBreakers.call(:video, :zoom, fn -> {:ok, :reached} end) == {:ok, :reached}
    end

    test "a test's breaker stops when the test does, dropping its snapshot" do
      {name, pid} =
        in_another_scope(fn ->
          ProviderBreakers.call(:calendar, :google, fn -> {:ok, :reached} end)
          name = ProviderBreakers.name(:calendar, :google)
          {name, GenServer.whereis(name)}
        end)

      # It may already have stopped by the time the monitor is set up.
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, reason} when reason in [:normal, :noproc]
      assert :ets.lookup(:circuit_breaker_state_table, name) == []
    end
  end

  describe "configuration" do
    test "lenient settings for OAuth providers and Nextcloud, defaults for the rest" do
      lenient = %{failure_threshold: 5, recovery_timeout: :timer.minutes(5)}
      default = %{failure_threshold: 3, recovery_timeout: :timer.minutes(2)}

      for {kind, provider, expected} <- [
            {:calendar, :google, lenient},
            {:calendar, :outlook, lenient},
            {:calendar, :caldav, default},
            {:calendar, :exchange, default},
            {:calendar, :nextcloud, %{failure_threshold: 4, recovery_timeout: :timer.minutes(3)}},
            {:video, :google_meet, lenient},
            {:video, :teams, lenient},
            {:video, :zoom, lenient},
            {:video, :mirotalk, default}
          ] do
        assert Map.take(ProviderBreakers.config(kind, provider), Map.keys(expected)) == expected,
               "#{kind} #{provider}"
      end
    end

    # Each with the shapes its client answers a rate limit and an outage in.
    for {kind, provider, limited, down} <- [
          {:calendar, :google, {:error, :rate_limited, "Too many requests"},
           {:error, :server_error, "HTTP 503"}},
          {:calendar, :outlook, {:error, :rate_limited, "retry_after:30"},
           {:error, :server_error, "HTTP 503"}},
          {:video, :google_meet, {:error, {:http_error, 429, "Too many"}},
           {:error, {:http_error, 503, "Down"}}},
          {:video, :teams, {:error, {:http_error, 429, "Too many"}},
           {:error, {:http_error, 503, "Down"}}},
          {:video, :zoom, {:error, {:http_error, 429, "Too many"}},
           {:error, {:http_error, 503, "Down"}}}
        ] do
      @kind kind
      @provider provider
      @limited limited
      @down down

      test "one account's #{provider} rate limits leave the #{kind} breaker all share closed" do
        for _attempt <- 1..(ProviderBreakers.config(@kind, @provider).failure_threshold + 1) do
          assert ProviderBreakers.call(@kind, @provider, fn -> @limited end) == @limited
        end

        assert %{status: :closed} = ProviderBreakers.status(@kind, @provider)
      end

      test "a #{provider} outage opens its #{kind} breaker" do
        for _attempt <- 1..ProviderBreakers.config(@kind, @provider).failure_threshold do
          ProviderBreakers.call(@kind, @provider, fn -> @down end)
        end

        assert %{status: :open} = ProviderBreakers.status(@kind, @provider)
      end
    end

    # A self-hosted server's breaker is its own, and it asks for a pause.
    test "rate limits count against a self-hosted server" do
      host = unique_host()

      for _attempt <- 1..ProviderBreakers.config(:calendar, :caldav).failure_threshold do
        ProviderBreakers.call_with_host(:calendar, :caldav, host, fn ->
          {:error, :rate_limited}
        end)
      end

      assert %{status: :open} = ProviderBreakers.status(:calendar, :caldav, host)
    end

    # One booking page reading a hanging server gets a failure every 40 seconds
    # at most, so a shorter window would never see a threshold's worth.
    test "a customer's own calendar server is given time to fail often enough" do
      for provider <- [:caldav, :nextcloud, :radicale, :exchange] do
        config = ProviderBreakers.config(:calendar, provider)

        assert config.time_window >= config.failure_threshold * CalDAV.Base.read_budget_ms(),
               "#{provider}"

        assert config.success_clears_failures, "#{provider}"
      end
    end

    test "a provider with one address for everybody keeps the short window" do
      for provider <- [:google, :outlook, :icloud] do
        config = ProviderBreakers.config(:calendar, provider)

        assert config.time_window == :timer.minutes(1), "#{provider}"
        refute config.success_clears_failures, "#{provider}"
      end
    end

    test "the supervisor starts each provider breaker with its configuration" do
      for kind <- [:calendar, :video],
          {provider, %{id: name}} <-
            Enum.zip(ProviderBreakers.providers(kind), ProviderBreakers.child_specs(kind)) do
        expected = ProviderBreakers.config(kind, provider)
        assert %{config: ^expected} = :sys.get_state(name), "#{kind} #{provider}"
      end
    end

    test "a test's own provider breaker starts with the same configuration" do
      for kind <- [:calendar, :video], provider <- ProviderBreakers.providers(kind) do
        expected = ProviderBreakers.config(kind, provider)

        assert %{config: ^expected} = ProviderBreakers.status(kind, provider),
               "#{kind} #{provider}"
      end
    end

    test "the wrappers delegate to their kind" do
      assert CalendarCircuitBreaker.get_config(:google) ==
               ProviderBreakers.config(:calendar, :google)

      assert VideoCircuitBreaker.get_config(:teams) == ProviderBreakers.config(:video, :teams)
    end

    test "video jobs snooze past the longest video recovery timeout" do
      longest_ms =
        :video
        |> ProviderBreakers.providers()
        |> Enum.map(&ProviderBreakers.config(:video, &1).recovery_timeout)
        |> Enum.max()

      assert VideoCircuitBreaker.max_recovery_seconds() == div(longest_ms, 1_000)
      assert VideoCircuitBreaker.max_recovery_seconds() == 300
    end
  end
end
