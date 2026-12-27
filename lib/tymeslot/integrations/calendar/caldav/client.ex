defmodule Tymeslot.Integrations.Calendar.CalDAV.Client do
  @moduledoc """
  The connected CalDAV client every CalDAV-family provider hands to
  `Base.*` and `Http.*`.

  A struct rather than a plain map because it carries the integration's
  decrypted password, and only a struct can refuse to print it:
  `@derive {Inspect, except: [:password]}` masks the field wherever the client
  is inspected, however carefully the schema that produced the value marked it
  `redact: true`. See `Tymeslot.Infrastructure.ProxyCredentials` for the full
  reasoning.

  Build one through `build_client/2`, or `build_provider_client/4` and
  `client_for_integration/1` on top of it (`Providers.CaldavCommon`
  delegates all three); nothing else should construct it directly.
  """

  alias Tymeslot.Integrations.Calendar.CalDAV.Family
  alias Tymeslot.Integrations.Calendar.CalDAV.ServerDetector

  @derive {Inspect, except: [:password]}
  defstruct [
    :base_url,
    :username,
    :password,
    :provider,
    # The integration the client was built for, carried for log context
    # only; a client built from a submitted form has none yet.
    :calendar_integration_id,
    # The zone of the calendar's owner, on whose clock a read places the events
    # that name none (`ICalNormaliser.FloatingTimes`). Set by whoever builds the
    # client to read events for that owner (`ClientManager`, `CalDAV.MissingBookings`).
    :owner_timezone,
    calendar_paths: [],
    # Every collection on the integration a write is allowed to target, which
    # is not the same as the one this client defaults to. A booking client
    # addresses one collection, but the calendar grid lets the organiser pick
    # another, and `CaldavCommon.create_event/2` needs a list to check that
    # choice against: a `calendar_id` off the event payload is caller-supplied
    # and must never be able to send a write to an arbitrary path.
    writable_calendar_paths: [],
    # Collections shared with the account as busy times only, read through
    # the free-busy-query REPORT rather than calendar-query (`CalDAV.FreeBusy`).
    free_busy_paths: [],
    # Set only for a discovery a person asked for (validating a connection,
    # reconnecting it): it has to reach a server whose host breaker its
    # earlier failures opened, since that is how the breaker gets closed.
    # Those paths are rate-limited per user already.
    skip_breaker: false,
    # The integration's stored calendar list, for a rediscovery only: a
    # delegator whose server does not answer keeps the calendars last listed
    # for them (`CalDAV.ProxyDiscovery`). Empty for every other client.
    known_calendars: []
  ]

  @type t :: %__MODULE__{
          base_url: String.t(),
          username: String.t() | nil,
          password: String.t() | nil,
          provider: atom(),
          calendar_integration_id: pos_integer() | nil,
          owner_timezone: String.t() | nil,
          calendar_paths: [String.t()],
          writable_calendar_paths: [String.t()],
          free_busy_paths: [String.t()],
          skip_breaker: boolean(),
          known_calendars: [Tymeslot.Integrations.Calendar.CalendarEntry.t()]
        }

  @doc """
  `url` trimmed of surrounding whitespace and any trailing slash, the form
  every client's `base_url` is stored in; `nil` becomes `""`.
  """
  @spec normalize_url(String.t() | nil) :: String.t()
  def normalize_url(nil), do: ""

  def normalize_url(url) when is_binary(url) do
    url
    |> String.trim()
    |> String.trim_trailing("/")
  end

  @doc """
  Log metadata naming the integration `client` was built for, or none for a
  client that has no integration yet.
  """
  @spec log_context(map()) :: keyword()
  def log_context(%{calendar_integration_id: id}) when is_integer(id),
    do: [calendar_integration_id: id]

  def log_context(_client), do: []

  @doc """
  Builds a provider's client from the config its `new/1` is given, with the
  base URL and calendar paths already put into that provider's own form.

  The credentials and `:writable_calendar_paths` are carried over as given.
  Dropping the writable paths would make the client write every event to its
  booking calendar, whichever calendar the organiser had picked.
  """
  @spec build_provider_client(map(), atom(), String.t() | nil, [String.t()]) :: t()
  def build_provider_client(config, provider, base_url, calendar_paths) do
    build_client(
      %{
        base_url: base_url,
        username: config[:username],
        password: config[:password],
        calendar_paths: calendar_paths,
        writable_calendar_paths: config[:writable_calendar_paths],
        free_busy_paths: config[:free_busy_paths],
        skip_breaker: config[:skip_breaker] || false,
        calendar_integration_id: config[:calendar_integration_id],
        known_calendars: config[:known_calendars]
      },
      provider: provider
    )
  end

  @doc """
  Builds the client struct downstream Base.* functions run on.

  Accepts atom- or string-keyed config with `:base_url`, `:username`,
  `:password`, `:calendar_paths`, and `:writable_calendar_paths`; takes the provider from
  `opts`. This is the only place a `Client` is constructed, which is what
  makes the password's inspect-time redaction hold for every CalDAV-family
  provider.
  """
  @spec build_client(%{atom() => term()} | %{String.t() => term()}, keyword()) :: t()
  def build_client(config, opts) when is_map(config) do
    provider = Keyword.fetch!(opts, :provider)

    %__MODULE__{
      base_url: normalize_url(Map.get(config, :base_url) || Map.get(config, "base_url")),
      username: Map.get(config, :username) || Map.get(config, "username"),
      password: Map.get(config, :password) || Map.get(config, "password"),
      calendar_paths: Map.get(config, :calendar_paths) || [],
      writable_calendar_paths:
        Map.get(config, :writable_calendar_paths) ||
          Map.get(config, "writable_calendar_paths") || [],
      free_busy_paths: Map.get(config, :free_busy_paths) || [],
      skip_breaker: Map.get(config, :skip_breaker, false),
      calendar_integration_id: Map.get(config, :calendar_integration_id),
      known_calendars: Map.get(config, :known_calendars) || [],
      provider: provider
    }
  end

  # The provider is a string on the integration row and an atom on the client,
  # so the mapping belongs here, with the client it feeds. A generic
  # `"caldav"` row is not in it: its client takes the server type detected
  # from the URL, as every other generic CalDAV client does, so that its
  # calls trip the host breaker a reset closes
  # (`Tymeslot.Integrations.Calendar.CircuitBreaker.breaker_key/2`). Read at
  # runtime rather than into a module attribute, so the struct module, which much of the app
  # compiles against, takes no compile-time dependency on `Family`.

  @doc """
  Builds a client from a stored calendar integration row.
  """
  @spec client_for_integration(map()) :: t()
  def client_for_integration(integration) do
    build_client(
      %{
        base_url: integration.base_url,
        username: integration.username,
        password: integration.password,
        calendar_paths: integration.calendar_paths,
        calendar_integration_id: Map.get(integration, :id)
      },
      provider: client_provider(integration)
    )
  end

  defp client_provider(%{provider: provider, base_url: base_url}) do
    case Map.fetch(Family.client_providers(), provider) do
      {:ok, provider_atom} -> provider_atom
      :error -> ServerDetector.client_provider(base_url)
    end
  end
end
