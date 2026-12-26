defmodule Tymeslot.Integrations.Shared.ProviderBreakers do
  @moduledoc """
  The circuit breakers guarding calendar and video provider calls, one module
  for both kinds.

  Each kind has a breaker per provider, started by `CircuitBreakerSupervisor`
  from the `child_specs/1` the application passes it, and a breaker per server host, started on first use
  under `DynamicCircuitBreakerSupervisor`. Self-hosted providers (the CalDAV
  family, Exchange, MiroTalk) pass the host of their `base_url` so that one
  tenant's outage cannot trip calls to another tenant's server; OAuth
  providers share the provider-level breaker.

  Every reader of a host breaker (`status/3`, `reset/3`) derives the host with
  `host_from_base_url/1`, and `name/3` downcases it, so the breaker a call trips
  and the one a health check reads or a reconnect resets are the same process.
  Host breakers are keyed by the tuple `{kind, provider, host}` in
  `CircuitBreakerRegistry`, so two hosts differing only in punctuation never
  share one.

  In the test suite every breaker is a test's own: `name/3` adds the caller's
  `Tymeslot.ProcessScope` to the key, so a provider's breaker is registered
  per test like a host's, started on first use, and stopped when the test
  exits. One test tripping a breaker then never refuses another's calls.

  A host breaker never alerts the operator: the server is a customer's or a
  hosted service's, and its outage is not the operator's to fix. A
  provider-level breaker guards what every account shares, the deployment's
  own app credentials and quota included, so it alerts once its incident has
  outlasted a blip (`@shared_alert_after`). Every opening is logged.

  `Tymeslot.Integrations.Calendar.CircuitBreaker` and
  `Tymeslot.Integrations.Video.CircuitBreaker` are the per-kind entry points.
  """

  alias Tymeslot.Infrastructure.BreakerOutcome
  alias Tymeslot.Infrastructure.CircuitBreaker
  alias Tymeslot.Infrastructure.Logging.HostLabel
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.ProviderConfig, as: CalendarProviderConfig
  alias Tymeslot.Integrations.Shared.FailureLevel
  alias Tymeslot.Integrations.Video.ProviderConfig, as: VideoProviderConfig
  # Unused when `@scoped` (below) compiles the scoped branch out.
  alias Tymeslot.ProcessScope, warn: false
  require Logger

  @registry Tymeslot.Infrastructure.CircuitBreakerRegistry
  # Whether breakers are a test's own (see the moduledoc); set in config/test.exs.
  @scoped Application.compile_env(:tymeslot, :process_scoped_test_state, false)
  @dynamic_supervisor Tymeslot.Infrastructure.DynamicCircuitBreakerSupervisor

  @type kind :: :calendar | :video

  @typedoc """
  What a wrapped call resolves to.

  The same shape as `t:Tymeslot.Infrastructure.CircuitBreaker.result/0` minus
  `{:provider_error, reason}`, which is translated to `{:error, reason}`.
  """
  @type result :: :ok | {:ok, any()} | {:error, any()} | {:error, any(), any()}

  @default_config %{
    failure_threshold: 3,
    time_window: :timer.minutes(1),
    recovery_timeout: :timer.minutes(2),
    half_open_requests: 2,
    success_clears_failures: false
  }

  @shared_alert_after :timer.minutes(15)

  # OAuth providers are more lenient, since every account shares the one
  # breaker; Nextcloud slightly so, for its heavier server operations. Every
  # other provider takes the defaults.
  @lenient %{failure_threshold: 5, recovery_timeout: :timer.minutes(5)}

  # The rate limits of the OAuth providers are each account's own, while every
  # account shares their breaker, so it does not count them:
  #
  #   * Google Calendar: per user or per calendar. The limits on the whole
  #     project that name themselves still count.
  #     https://developers.google.com/workspace/calendar/api/guides/errors
  #   * Outlook, and Teams rooms, which are Outlook events: per mailbox.
  #     https://learn.microsoft.com/en-us/graph/throttling-limits
  #   * Google Meet: per user, and per project. Its answers do not say which.
  #     https://developers.google.com/workspace/meet/api/guides/limits
  #   * Zoom: per account.
  #
  # The provider-wide limits that cannot be told apart go uncounted too: a job
  # that meets one waits or backs off by itself.
  @per_account_limits &BreakerOutcome.classify_per_account_limits/1

  # A customer's own calendar server may be asked for by one booking page
  # alone, one read after another, and a read of one that hangs takes up to 40
  # seconds (`CalDAV.Base.read_budget_ms/0`): the window has to hold a
  # threshold's worth of those. A success clears the count, or a few timeouts
  # scattered among good reads would open the breaker and leave the booking
  # page without times.
  @own_server %{time_window: :timer.minutes(5), success_clears_failures: true}

  # The self-hosted providers, bar those that connect to one service's
  # fixed address.
  @own_server_providers Enum.filter(
                          CalendarProviderConfig.caldav_based_providers() ++
                            CalendarProviderConfig.ews_providers(),
                          &is_nil(CalendarProviderConfig.locked_url_for(&1))
                        )

  @kinds %{
    calendar: %{
      label: "Calendar",
      providers: CalendarProviderConfig.providers_with_circuit_breakers(),
      configs:
        @own_server_providers
        |> Map.new(&{&1, @own_server})
        |> Map.merge(%{
          google: @lenient,
          outlook: @lenient,
          nextcloud:
            Map.merge(@own_server, %{failure_threshold: 4, recovery_timeout: :timer.minutes(3)})
        }),
      classifiers: %{google: @per_account_limits, outlook: @per_account_limits}
    },
    video: %{
      label: "Video",
      # Every known provider, switched off or not: a provider switched off
      # still serves the integrations connected before the switch.
      providers:
        Enum.filter(
          VideoProviderConfig.known_providers(),
          &VideoProviderConfig.circuit_breaker_enabled?/1
        ),
      configs:
        for(
          provider <- VideoProviderConfig.known_providers(),
          VideoProviderConfig.oauth_provider?(provider),
          into: %{},
          do: {provider, @lenient}
        ),
      classifiers: %{
        google_meet: @per_account_limits,
        teams: @per_account_limits,
        zoom: @per_account_limits
      }
    }
  }

  # The provider breakers' registered names, built once from a bounded,
  # compile-time provider list.
  @static_names (for {kind, %{providers: providers}} <- @kinds,
                     provider <- providers,
                     into: %{} do
                   # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
                   {{kind, provider}, :"#{kind}_breaker_#{provider}"}
                 end)

  defguardp is_host(host) when is_binary(host) and host != ""

  @doc "The providers of `kind` that have a provider-level breaker."
  @spec providers(kind()) :: [atom()]
  def providers(kind), do: @kinds |> Map.fetch!(kind) |> Map.fetch!(:providers)

  @doc "The breaker configuration for `provider` of `kind`."
  @spec config(kind(), atom()) :: map()
  def config(kind, provider) do
    Map.merge(
      @default_config,
      @kinds |> Map.fetch!(kind) |> Map.fetch!(:configs) |> Map.get(provider, %{})
    )
  end

  @doc "Child specs for the provider-level breakers of `kind`."
  @spec child_specs(kind()) :: [Supervisor.child_spec()]
  def child_specs(kind) do
    for provider <- providers(kind) do
      name = Map.fetch!(@static_names, {kind, provider})

      Supervisor.child_spec(
        {CircuitBreaker,
         name: name,
         config: config(kind, provider),
         labels: labels(kind, provider),
         alert_after: alert_after(nil)},
        id: name
      )
    end
  end

  # What every breaker of `provider` reports its state changes under.
  defp labels(kind, provider), do: [kind: kind, provider: provider]

  defp alert_after(host) when is_host(host), do: :never
  defp alert_after(_host), do: @shared_alert_after

  @doc """
  The registered name of `provider`'s breaker, or of its breaker for `host`.

  Returns `nil` for a provider-level name of a provider that has none.
  """
  @spec name(kind(), atom(), String.t() | nil) :: GenServer.name() | nil
  def name(kind, provider, host \\ nil)

  def name(kind, provider, host) when is_atom(provider) and is_host(host),
    do: registered({kind, provider, String.downcase(host)})

  def name(kind, provider, _host), do: provider_name(kind, provider)

  if @scoped do
    defp provider_name(kind, provider) do
      if Map.has_key?(@static_names, {kind, provider}), do: registered({kind, provider, nil})
    end

    defp registered(key), do: {:via, Registry, {@registry, {ProcessScope.current(), key}}}

    defp owner, do: [owner: ProcessScope.current()]
  else
    defp provider_name(kind, provider), do: Map.get(@static_names, {kind, provider})

    defp registered(key), do: {:via, Registry, {@registry, key}}

    defp owner, do: []
  end

  @doc """
  The host of a self-hosted provider's `base_url`, for keying its breaker.

  Returns `nil` when `base_url` is absent or has no host; the caller then
  falls back to the provider-level breaker, as OAuth providers do.
  """
  @spec host_from_base_url(String.t() | nil) :: String.t() | nil
  def host_from_base_url(base_url) when is_binary(base_url) do
    case URI.parse(base_url) do
      %URI{host: host} when is_host(host) -> host
      _other -> nil
    end
  end

  def host_from_base_url(_base_url), do: nil

  @doc """
  Runs `fun` through `provider`'s breaker: its host breaker when `opts` carry
  a `:host`, started on first use, and the provider-level breaker otherwise.
  `skip_breaker: true` runs `fun` unguarded. `quiet: true` leaves logging the
  failure to the caller, for one that logs every failure of its own with
  what the breaker cannot know.
  """
  @spec with_breaker(kind(), atom(), keyword(), (-> any())) :: any()
  def with_breaker(kind, provider, opts, fun) when is_function(fun, 0) do
    host = Keyword.get(opts, :host)
    quiet? = Keyword.get(opts, :quiet, false)

    cond do
      Keyword.get(opts, :skip_breaker, false) ->
        fun.()

      is_host(host) ->
        name = name(kind, provider, host)
        ensure_started(name, kind, provider, host)
        run(name, kind, [provider: provider, host: HostLabel.label(host)], fun, quiet?)

      true ->
        call(kind, provider, fun, quiet?)
    end
  end

  @doc "Runs `fun` through `provider`'s provider-level breaker."
  @spec call(kind(), atom(), (-> any())) :: result()
  def call(kind, provider, fun) when is_function(fun, 0), do: call(kind, provider, fun, false)

  defp call(kind, provider, fun, quiet?) do
    case name(kind, provider) do
      nil ->
        {:error, {:invalid_provider, provider}}

      name ->
        ensure_started(name, kind, provider, nil)
        run(name, kind, [provider: provider], fun, quiet?)
    end
  end

  @doc "Runs `fun` through `provider`'s breaker for `host`, starting it if needed."
  @spec call_with_host(kind(), atom(), String.t(), (-> any())) :: result()
  def call_with_host(kind, provider, host, fun)
      when is_atom(provider) and is_host(host) and is_function(fun, 0) do
    name = name(kind, provider, host)
    ensure_started(name, kind, provider, host)
    run(name, kind, [provider: provider, host: HostLabel.label(host)], fun, false)
  end

  @doc """
  The status map of `provider`'s breaker, or of its breaker for `host`
  (derive it with `host_from_base_url/1`).

  `{:error, :breaker_not_found}` when the breaker is not running, which for a
  host breaker means no call has gone through it since it last idled out.
  """
  @spec status(kind(), atom(), String.t() | nil) :: map() | {:error, term()}
  def status(kind, provider, host \\ nil) do
    with {:ok, name} <- existing(kind, provider, host), do: CircuitBreaker.status(name)
  end

  @doc """
  Whether a call through `provider`'s breaker, or its breaker for `host`, would
  be refused right now.

  Unlike `status/3`, whose stored status stays `:open` until a call goes
  through the breaker, this follows the recovery timeout: an open breaker past
  it reads as not refusing. A breaker that is not running refuses nothing.
  """
  @spec refusing?(kind(), atom(), String.t() | nil) :: boolean()
  def refusing?(kind, provider, host \\ nil) do
    case existing(kind, provider, host) do
      {:ok, name} -> CircuitBreaker.refusing?(name)
      {:error, _reason} -> false
    end
  catch
    # The breaker can idle out between `existing/3` and the read.
    :exit, _reason -> false
  end

  @doc """
  Closes `provider`'s breaker, or its breaker for `host` (see `status/3`).

  Logged only when the breaker was not already closed: a caller resets after
  every success, and most of those resets change nothing.
  """
  @spec reset(kind(), atom(), String.t() | nil) :: :ok | {:error, term()}
  def reset(kind, provider, host \\ nil) do
    with {:ok, name} <- existing(kind, provider, host) do
      tripped? = tripped?(name)
      CircuitBreaker.reset(name)

      if tripped? do
        Logger.info("Circuit breaker reset",
          service: label(kind),
          provider: provider,
          host: HostLabel.label(host)
        )
      end

      :ok
    end
  end

  defp tripped?(name) do
    CircuitBreaker.status(name).status != :closed
  catch
    # The breaker can idle out between `existing/3` and the read.
    :exit, _reason -> false
  end

  @doc "Whether the breaker registered as `name` is running."
  @spec breaker_exists?(GenServer.name()) :: boolean()
  def breaker_exists?({:via, Registry, {registry, key}}), do: Registry.lookup(registry, key) != []
  def breaker_exists?(name) when is_atom(name), do: Process.whereis(name) != nil

  defp existing(kind, provider, host) do
    case name(kind, provider, host) do
      nil ->
        {:error, {:invalid_provider, provider}}

      name ->
        # A provider-level breaker always exists, a test's own included.
        unless is_host(host), do: ensure_started(name, kind, provider, nil)
        if breaker_exists?(name), do: {:ok, name}, else: {:error, :breaker_not_found}
    end
  end

  # The statically named provider breakers are started by
  # `CircuitBreakerSupervisor`; every registered one is started here.
  defp ensure_started(name, _kind, _provider, _host) when is_atom(name), do: :ok

  defp ensure_started(name, kind, provider, host) do
    unless breaker_exists?(name) do
      DynamicSupervisor.start_child(
        @dynamic_supervisor,
        {CircuitBreaker,
         [
           name: name,
           config: config(kind, provider),
           labels: labels(kind, provider),
           alert_after: alert_after(host),
           idle_timeout: CircuitBreaker.default_idle_timeout()
         ] ++ owner()}
      )
    end
  end

  defp run(name, kind, context, fun, quiet?) do
    if breaker_exists?(name) do
      result = CircuitBreaker.call(name, fun, classify: classifier(kind, context[:provider]))
      if quiet?, do: quiet(result), else: log_and_map(result, kind, context)
    else
      Logger.error("Circuit breaker not found - it should be started by supervisor",
        provider: context[:provider],
        breaker_name: HostLabel.process_name(name)
      )

      {:error, :breaker_not_found}
    end
  rescue
    error -> breaker_error(error, kind, context)
  catch
    # `breaker_exists?/1` and `CircuitBreaker.call/3` are two separate
    # messages, so the breaker can stop (idle timeout, crash) in between;
    # `GenServer.call/3` then exits with `:noproc`, which `rescue` cannot see.
    :exit, reason -> breaker_error(without_breaker_call(reason, name), kind, context)
  end

  # The exit of a call to the breaker itself quotes the breaker's name, and
  # with it the host.
  defp without_breaker_call({cause, {GenServer, :call, [name | _args]}}, name), do: cause
  defp without_breaker_call(reason, _name), do: reason

  defp classifier(kind, provider) do
    @kinds
    |> Map.fetch!(kind)
    |> Map.fetch!(:classifiers)
    |> Map.get(provider, &BreakerOutcome.classify/1)
  end

  defp quiet({:provider_error, reason}), do: {:error, reason}
  defp quiet(result), do: result

  defp log_and_map(:ok, _kind, _context), do: :ok
  defp log_and_map({:ok, _result} = ok, _kind, _context), do: ok

  defp log_and_map({:error, :circuit_open} = error, kind, context) do
    Logger.warning(prefixed(context, "Circuit breaker open"), [service: label(kind)] ++ context)
    error
  end

  defp log_and_map({:provider_error, reason}, kind, context) do
    log_failure(reason, kind, context)
    {:error, reason}
  end

  defp log_and_map({:error, _reason, _message} = error, kind, context) do
    log_failure(error, kind, context)
    error
  end

  defp log_and_map({:error, reason} = error, kind, context) do
    log_failure(reason, kind, context)
    error
  end

  defp log_failure(reason, kind, context) do
    Logger.log(
      FailureLevel.of(reason),
      prefixed(context, "Operation failed"),
      [service: label(kind), error: LogFormat.reason(reason)] ++ context
    )
  end

  defp breaker_error(reason, kind, context) do
    Logger.error(
      prefixed(context, "Circuit breaker error"),
      [service: label(kind), error: LogFormat.reason(reason)] ++ context
    )

    {:error, :circuit_breaker_error}
  end

  # "Circuit breaker open" becomes "Host circuit breaker open" for a host breaker.
  defp prefixed(context, <<first::utf8, rest::binary>> = message) do
    if Keyword.has_key?(context, :host),
      do: "Host " <> String.downcase(<<first::utf8>>) <> rest,
      else: message
  end

  defp label(kind), do: @kinds |> Map.fetch!(kind) |> Map.fetch!(:label)
end
