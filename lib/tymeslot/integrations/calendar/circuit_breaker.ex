defmodule Tymeslot.Integrations.Calendar.CircuitBreaker do
  @moduledoc """
  The calendar providers' circuit breakers: `ProviderBreakers` for the
  `:calendar` kind, plus `breaker_key/2`, which knows which breaker a
  calendar integration's calls trip.

  ## Servers shared by many accounts

  An account at a hosted CalDAV service can be connected as that service or as
  generic CalDAV, and one host must not have a breaker for each: an outage
  would have to be noticed twice. The services in `@shared_hosts` are therefore
  told by their host, and all calls to one run through the same breaker
  (`client_key/2`). That breaker speaks for every account there, so one
  account's successful test is no reason to close it (`shared_host?/1`).
  """

  alias Tymeslot.Integrations.Calendar.CalDAV.ServerDetector
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Shared.ProviderBreakers

  # Self-hosted providers run every call through a breaker keyed by their
  # server's host (CalDAV events and discovery, the Exchange client); the
  # OAuth providers share the provider-level breaker.
  @host_keyed_providers ProviderConfig.caldav_based_providers() ++
                          ProviderConfig.ews_providers()

  # The domain of each such service (its subdomains included) and the provider
  # its breakers are keyed by.
  @shared_hosts [
    {"icloud.com", :apple},
    {"mailbox.org", :mailbox_org},
    {"infomaniak.com", :caldav}
  ]

  @doc "See `ProviderBreakers.call/3`."
  @spec call(atom(), (-> any())) :: ProviderBreakers.result()
  def call(provider, fun), do: ProviderBreakers.call(:calendar, provider, fun)

  @doc "See `ProviderBreakers.with_breaker/4`."
  @spec with_breaker(atom(), keyword(), (-> any())) :: any()
  def with_breaker(provider, opts, fun),
    do: ProviderBreakers.with_breaker(:calendar, provider, opts, fun)

  @doc """
  The `{provider, host}` of the breaker that `provider`'s calls to `base_url`
  actually trip, to pass to `status/2` and `reset/2`.

  Self-hosted providers key it by their server's host, and by the provider
  their client carries, which is not always the integration's: a generic
  CalDAV client takes the server type detected from the URL
  (`CalDAV.ServerDetector.client_provider/1`), so a `:caldav` integration at
  `/remote.php/dav` trips a `:nextcloud` breaker. A server shared by many
  accounts has one breaker whatever the provider (see the moduledoc). Every
  other provider runs through its provider-level breaker, and gets a `nil`
  host.
  """
  @spec breaker_key(atom(), String.t() | nil) :: {atom(), String.t() | nil}
  def breaker_key(:caldav, base_url),
    do: client_key(ServerDetector.client_provider(base_url), base_url)

  def breaker_key(provider, base_url) when provider in @host_keyed_providers,
    do: client_key(provider, base_url)

  def breaker_key(provider, _base_url), do: {provider, nil}

  @doc """
  `breaker_key/2` for a CalDAV client, by the provider the client itself
  carries.
  """
  @spec client_key(atom(), String.t() | nil) :: {atom(), String.t() | nil}
  def client_key(provider, base_url) do
    host = ProviderBreakers.host_from_base_url(base_url)
    {shared_provider(host) || provider, host}
  end

  @doc "Whether `host` is a service's server, shared by many accounts."
  @spec shared_host?(String.t() | nil) :: boolean()
  def shared_host?(host), do: shared_provider(host) != nil

  defp shared_provider(nil), do: nil

  defp shared_provider(host) do
    host = String.downcase(host)

    Enum.find_value(@shared_hosts, fn {domain, provider} ->
      if host == domain or String.ends_with?(host, "." <> domain), do: provider
    end)
  end

  @doc "See `ProviderBreakers.status/3`; derive the arguments with `breaker_key/2`."
  @spec status(atom(), String.t() | nil) :: map() | {:error, term()}
  def status(provider, host \\ nil), do: ProviderBreakers.status(:calendar, provider, host)

  @doc "See `ProviderBreakers.refusing?/3`; derive the arguments with `breaker_key/2`."
  @spec refusing?(atom(), String.t() | nil) :: boolean()
  def refusing?(provider, host \\ nil), do: ProviderBreakers.refusing?(:calendar, provider, host)

  @doc "See `ProviderBreakers.reset/3`; derive the arguments with `breaker_key/2`."
  @spec reset(atom(), String.t() | nil) :: :ok | {:error, term()}
  def reset(provider, host \\ nil), do: ProviderBreakers.reset(:calendar, provider, host)

  @doc "See `ProviderBreakers.config/2`."
  @spec get_config(atom()) :: map()
  def get_config(provider), do: ProviderBreakers.config(:calendar, provider)
end
