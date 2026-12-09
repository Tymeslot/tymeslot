defmodule Tymeslot.Integrations.Calendar.CalDAV.Provider do
  @moduledoc """
  The generic CalDAV calendar provider.

  It delegates common CalDAV operations to the shared base module and
  handles only provider-specific configuration.

  The provider automatically detects known CalDAV server types (Radicale,
  Nextcloud, ownCloud, Baikal, SabreDAV) and adjusts path structures
  accordingly for proper authentication and discovery.
  """

  @behaviour Tymeslot.Integrations.Calendar.Provider

  alias Tymeslot.Integrations.Calendar.CalDAV.EventProcessor
  alias Tymeslot.Integrations.Calendar.CalDAV.ServerDetector
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.Providers.CaldavCommon
  alias Tymeslot.Integrations.Calendar.Shared.ProviderCommon
  alias Tymeslot.Integrations.Shared.ProviderConfigHelper
  alias Tymeslot.Utils.MapKeys

  @impl Tymeslot.Integrations.Calendar.Provider
  def provider_type, do: :caldav

  @impl Tymeslot.Integrations.Calendar.Provider
  def display_name, do: "CalDAV"

  @impl Tymeslot.Integrations.Calendar.Provider
  def connection_test_bucket, do: :caldav

  @doc "Returns the component module that renders the CalDAV-family configuration form"
  @spec setup_component() :: module()
  def setup_component,
    do: TymeslotWeb.Components.Dashboard.Integrations.Calendar.CaldavFamilyConfig

  @impl Tymeslot.Integrations.Calendar.Provider
  def config_schema do
    %{
      base_url: %{
        type: :string,
        required: true,
        description: "CalDAV server URL"
      },
      username: %{
        type: :string,
        required: true,
        description: "Username for authentication"
      },
      password: %{
        type: :string,
        required: true,
        description: "Password for authentication"
      },
      calendar_paths: %{
        type: :list,
        required: false,
        description: "Specific calendar paths (auto-discovered if not provided)"
      }
    }
  end

  # Structural validation only, in line with every other provider's
  # `validate_config/1`: the caller that needs connectivity
  # (`Calendar.Creation.prevalidate_config/1`) invokes `validate_config/1` first
  # and then `perform_connection_test/1`. Folding a connectivity probe into this
  # callback would double-charge a rate-limited connection test that runs both
  # in sequence.
  @impl Tymeslot.Integrations.Calendar.Provider
  def validate_config(config) do
    with :ok <-
           ProviderConfigHelper.validate_required_fields(config, [:base_url, :username, :password]) do
      ProviderCommon.validate_url(config[:base_url])
    end
  end

  @impl Tymeslot.Integrations.Calendar.Provider
  def new(config) do
    base_url = MapKeys.get(config, :base_url)

    # Auto-detect server type and use detected type for proper path construction
    detected_provider = client_provider(base_url)

    common_config = %{
      base_url: if(is_binary(base_url), do: CaldavCommon.normalize_url(base_url), else: nil),
      username: MapKeys.get(config, :username),
      password: MapKeys.get(config, :password),
      calendar_paths: MapKeys.get(config, :calendar_paths) || [],
      writable_calendar_paths: MapKeys.get(config, :writable_calendar_paths),
      free_busy_paths: MapKeys.get(config, :free_busy_paths),
      skip_breaker: MapKeys.get(config, :skip_breaker) || false,
      calendar_integration_id: MapKeys.get(config, :calendar_integration_id),
      known_calendars: MapKeys.get(config, :known_calendars)
    }

    CaldavCommon.build_client(common_config, provider: detected_provider)
  end

  @doc """
  The provider a client for a server at `base_url` carries: the server type
  detected from the URL (`/remote.php/dav` is Nextcloud, for one), or plain
  `:caldav` for a server nothing identifies.

  The client's calls run through a host breaker keyed by this provider, so
  this is also how that breaker is found again; see
  `CalendarCircuitBreaker.breaker_key/2`.
  """
  @spec client_provider(String.t() | nil) :: atom()
  def client_provider(base_url) when is_binary(base_url) do
    case ServerDetector.detect_from_url(base_url) do
      # Use detected server types for proper path handling
      server_type
      when server_type in [
             :radicale,
             :nextcloud,
             :owncloud,
             :baikal,
             :baikal_legacy,
             :sabredav,
             :zimbra
           ] ->
        server_type

      # Fall back to generic caldav for unknown servers
      _other ->
        :caldav
    end
  end

  def client_provider(_base_url), do: :caldav

  @doc """
  Tests connection to the CalDAV server.

  Pure I/O — the caller (`Tymeslot.Integrations.Calendar.Connection`) decides
  whether and to whom the test is rate-limited.
  """
  @impl Tymeslot.Integrations.Calendar.Provider
  @spec perform_connection_test(map()) :: {:ok, String.t()} | {:error, atom() | String.t()}
  def perform_connection_test(integration) do
    integration
    |> new()
    |> CaldavCommon.test_connection()
  end

  @doc """
  Discovers available calendars on the CalDAV server.

  Pure I/O — rate limiting and caching discovery is the caller's job
  (`Tymeslot.Integrations.Calendar.Discovery`), not this provider's.
  """
  @impl Tymeslot.Integrations.Calendar.Provider
  @spec discover_calendars(map()) ::
          {:ok, [CalendarEntry.t()]}
          | {:error, Tymeslot.Integrations.Calendar.CalDAV.Base.error_reason()}
  def discover_calendars(client) do
    CaldavCommon.discover_calendars(client)
  end

  @impl Tymeslot.Integrations.Calendar.Provider
  def discover_calendars_for_integration(integration) do
    # Generic CalDAV uses the integration's virtual username/password fields
    # directly — credentials reach this path already in plaintext from the
    # connection flow rather than via the encrypted-fields decrypt round-trip
    # used by Radicale/Zimbra/etc.
    config = %{
      base_url: integration.base_url,
      username: integration.username,
      password: integration.password,
      calendar_paths: integration.calendar_paths,
      known_calendars: integration.calendar_list
    }

    # Pure I/O — rate limiting and caching this call is the caller's job
    # (`Tymeslot.Integrations.Calendar.Discovery`), not this provider's.
    discover_calendars(new(config))
  end

  @impl Tymeslot.Integrations.Calendar.Provider
  defdelegate build_client_configs(integration),
    to: ProviderCommon,
    as: :caldav_build_client_configs

  @impl Tymeslot.Integrations.Calendar.Provider
  defdelegate build_booking_client_config(integration),
    to: ProviderCommon,
    as: :caldav_build_booking_client_config

  @impl Tymeslot.Integrations.Calendar.Provider
  def create_event(client, event_data), do: CaldavCommon.create_event(client, event_data)

  @impl Tymeslot.Integrations.Calendar.Provider
  def update_event(client, uid, event_data),
    do: CaldavCommon.update_event(client, uid, event_data)

  @impl Tymeslot.Integrations.Calendar.Provider
  def delete_event(client, uid, opts \\ []), do: CaldavCommon.delete_event(client, uid, opts)

  @impl Tymeslot.Integrations.Calendar.Provider
  def fetch_event(client, event_ref), do: CaldavCommon.fetch_event(client, event_ref)

  @impl Tymeslot.Integrations.Calendar.Provider
  def find_moved_event(client, event_ref), do: CaldavCommon.find_moved_event(client, event_ref)

  @impl Tymeslot.Integrations.Calendar.Provider
  def list_events(client, opts), do: CaldavCommon.list_events(client, opts)

  @impl Tymeslot.Integrations.Calendar.Provider
  def list_events_representation, do: :raw

  @impl Tymeslot.Integrations.Calendar.Provider
  def convert_events(events), do: events

  @impl Tymeslot.Integrations.Calendar.Provider
  def normalise_events(raw_events, context),
    do: EventProcessor.normalise_events(raw_events, context)

  @impl Tymeslot.Integrations.Calendar.Provider
  def check_connectivity(client), do: CaldavCommon.check_connectivity(client)
end
