defmodule Tymeslot.Integrations.Calendar.Discovery do
  @moduledoc """
  The single choke point for calendar discovery: rate-limits and caches a
  discovery request, then dispatches it to the resolved provider module.
  For an already-persisted integration, the provider module is resolved
  exactly once and reused for both the rate-limit/cache wrapper and the
  dispatch itself — no second, independent resolution deeper in the call
  chain.

  Every discovery path — an already-persisted integration's "refresh
  calendar list", raw not-yet-persisted credentials
  (`discover_calendars_for_credentials/5`), and the CalDAV/Radicale
  pre-discovery that resolves what a new integration will sync
  (`maybe_discover_calendars/1`) — funnels through here. CalDAV-family
  providers and Exchange are metered and cached under the `:discovery`
  `Tymeslot.Integrations.Shared.ConnectionProbe` bucket; OAuth providers
  (Google, Outlook) are deliberately not, since their discovery is a single
  call to a fixed vendor endpoint rather than a server-side fetch of a
  user-supplied host — there is no outbound-request amplification to guard
  against, and no shared result worth caching.

  `Tymeslot.Integrations.Calendar.Shared.DiscoveryService` holds only the
  residue every discovery path shares (cache-key derivation, standardizing
  provider results); it has no provider dispatch and does not meter
  anything itself.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  require Logger

  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.Providers.ProviderRegistry
  alias Tymeslot.Integrations.Calendar.Selection
  alias Tymeslot.Integrations.Calendar.Shared.{DiscoveryCache, DiscoveryService, ErrorHandler}
  alias Tymeslot.Integrations.Shared.ConnectionProbe

  @caldav_provider_strings ProviderConfig.caldav_based_provider_strings()

  # Re-exported so callers can spell the classified error shape without
  # reaching past this boundary into the shared error handler.
  @type error_category :: ErrorHandler.error_category()

  @type discovery_credentials :: %{
          required(:url) => String.t(),
          required(:username) => String.t(),
          required(:password) => String.t()
        }

  @doc """
  Discover calendars for an existing integration using provider-specific logic.
  Returns {:ok, calendars} with standardized entries.

  CalDAV-family providers and Exchange are metered and cached here, charged to
  the integration's owner — every caller (dashboard "refresh calendar list", the
  post-OAuth auto-select) already sits behind the per-user
  `calendar_refresh` rate limit, so this is always a real, resolvable actor.
  OAuth providers dispatch straight to the callback, unmetered (see
  moduledoc).
  """
  @spec discover_calendars_for_integration(map()) ::
          {:ok, list()} | {:error, :discovery_unsupported | any()}
  def discover_calendars_for_integration(%{provider: provider} = integration) do
    with {:ok, provider_atom} <- ProviderConfig.parse_known(provider),
         {:ok, provider_module} <- provider_module_for(provider_atom) do
      cond do
        not exports_discovery?(provider_module) ->
          {:error, :discovery_unsupported}

        ProviderConfig.caldav_based?(provider_atom) or ProviderConfig.ews?(provider_atom) ->
          metered_integration_discovery(provider_atom, provider_module, integration)

        true ->
          call_discovery(provider_module, :discover_calendars_for_integration, [integration])
      end
    else
      _other ->
        {:error,
         dgettext("integrations_calendar", "Unknown provider: %{provider}", provider: provider)}
    end
  end

  @doc """
  Whether `integration`'s provider has calendars to discover for an existing
  integration. `discover_calendars_for_integration/1` is an optional
  `Tymeslot.Integrations.Calendar.Provider` callback; a provider without it
  (the debug provider) has a fixed calendar list, so there is nothing to
  rediscover.
  """
  @spec discovers_calendars?(%{:provider => String.t(), optional(atom()) => any()}) :: boolean()
  def discovers_calendars?(%{provider: provider}) do
    with {:ok, provider_atom} <- ProviderConfig.parse_known(provider),
         {:ok, provider_module} <- provider_module_for(provider_atom) do
      exports_discovery?(provider_module)
    else
      _other -> false
    end
  end

  @doc """
  Discovers calendars for a CalDAV-family provider given raw connection
  config, with caching and rate limiting.

  This is the metered/cached discovery core, used both by
  `discover_calendars_for_credentials/5` (not-yet-persisted credentials) and
  by `discover_caldav_calendar_paths/1` (the creation-flow's opportunistic
  pre-discovery).

  ## Parameters
  - `provider` - The provider type (any atom returned by
    `Tymeslot.Integrations.Calendar.ProviderConfig.caldav_based_providers/0`)
  - `config` - Configuration map with base_url, username, password
  - `opts` - Options:
    - `:force_refresh` - bypass the cache
    - `:actor` - required. Charged only on a real cache miss (i.e. only
      when discovery actually reaches the network), never on a cache hit.
    - `:skip_breaker` - reach the server even while its host breaker is
      open. Only for a discovery a person asked for, which is rate-limited
      already and is how a recovered server's breaker gets closed.

  ## Returns
  - `{:ok, calendars}` - List of discovered calendars
  - `{:error, {category, message}}` - A provider failure, classified from the
    raw error before `message` was localised. Callers that need to act on the
    failure read `category`; `message` is display text only.
  - `{:error, {:rate_limited, message}}` / `{:error, :unattributable}` - the
    rate-limit choke point's own refusals, passed through untouched.
    `:rate_limited` is deliberately distinct from the `:rate_limit` category,
    so the two 2-tuples never blur together.
  """
  @spec discover_calendars(
          atom(),
          %{
            required(:base_url) => String.t(),
            required(:username) => String.t(),
            required(:password) => String.t(),
            optional(:calendar_paths) => list(String.t())
          },
          keyword()
        ) ::
          {:ok, list(map())}
          | {:error, {:rate_limited, String.t()}}
          | {:error, :unattributable}
          | {:error, {ErrorHandler.error_category(), String.t()}}
  def discover_calendars(provider_atom, config, opts) do
    case Keyword.fetch(opts, :actor) do
      {:ok, actor} ->
        cache_key = DiscoveryService.build_cache_key(provider_atom, config, actor)
        force_refresh = Keyword.get(opts, :force_refresh, false)

        probe_and_cache(cache_key, actor, force_refresh, fn ->
          ErrorHandler.with_classified_error_handling(
            provider_atom,
            fn -> dispatch_discovery(provider_atom, with_breaker_opt(config, opts)) end,
            %{operation: "calendar_discovery"}
          )
        end)

      :error ->
        Logger.error("Calendar discovery attempted without a resolved actor",
          provider: provider_atom
        )

        {:error,
         {:unknown,
          dgettext(
            "integrations_calendar",
            "Calendar discovery could not be attributed to your account. Please try again."
          )}}
    end
  end

  @doc """
  Discover calendars using raw credentials before creating an integration.

  Returns `{:ok, %{calendars: standardized, discovery_credentials: %{...}}}`
  or `{:error, {category, message}}`. Every failure is classified from the raw
  error before its message is localised, so a caller can branch on `category`
  (see `Tymeslot.Integrations.Calendar.Reconnection`) without reading text
  that changes with the user's locale.
  """
  @spec discover_calendars_for_credentials(
          atom() | String.t(),
          String.t(),
          String.t(),
          String.t(),
          keyword()
        ) ::
          {:ok, %{calendars: list(), discovery_credentials: discovery_credentials()}}
          | {:error, {ErrorHandler.error_category(), String.t()}}
  def discover_calendars_for_credentials(provider, url, username, password, opts \\ []) do
    force_refresh = Keyword.get(opts, :force_refresh, false)

    case resolve_provider_atom(provider) do
      {:ok, provider_atom} ->
        with {:ok, provider_module} <- provider_module_for(provider_atom),
             client_config <- credentials_config(provider_atom, url, username, password, opts),
             :ok <-
               (case provider_module.validate_config(client_config) do
                  :ok -> :ok
                  {:error, reason} -> {:error, {:validation, reason}}
                end),
             {:ok, calendars} <-
               (case discover_calendars(provider_atom, client_config,
                       force_refresh: force_refresh,
                       actor: Keyword.fetch!(opts, :actor),
                       skip_breaker: Keyword.get(opts, :skip_breaker, false)
                     ) do
                  {:ok, cals} -> {:ok, cals}
                  {:error, reason} -> {:error, {:discovery, reason}}
                end) do
          standardized = DiscoveryService.standardize_calendar_data(calendars, provider_atom)

          {:ok,
           %{
             calendars: standardized,
             discovery_credentials: %{url: url, username: username, password: password}
           }}
        else
          error -> credentials_discovery_error(error, provider, provider_atom)
        end

      {:error, :unknown_provider} ->
        {:error,
         {:config,
          dgettext("integrations_calendar", "Unknown provider: %{provider}", provider: provider)}}
    end
  end

  @doc """
  Resolves the calendars a CalDAV-family integration is about to be created
  with. Non-CalDAV providers pass through unchanged.

  A caller that already carries a selection (`:calendar_list`, which the
  dashboard form fills from the calendars the user ticked) is left alone.
  Otherwise the server is asked what it has, and every calendar it answers
  with is selected — the connection forms that submit no selection (the
  onboarding wizard) mean "sync this account", not "sync nothing".

  Returns `{:error, %{discovery: message}}` when that leaves nothing to sync.
  A CalDAV sync iterates `calendar_paths` and nothing else, so an integration
  saved with an empty selection is inert: it can never sync, and it has no
  calendar to book into. Refusing here is the last moment the person
  connecting is still present to fix the URL or the credentials, or to create
  a calendar on a server that has none — Tymeslot never issues MKCALENDAR, so
  an account with no collection stays empty until its owner makes one in
  their own client. Every alternative surfaces the same dead end hours later
  and a long way from its cause.

  `calendar_list` and `calendar_paths` are written together, through
  `Tymeslot.Integrations.Calendar.Selection.calendar_list_attrs/1`. Writing
  the paths alone leaves an empty calendar list behind, and the first
  re-discovery then derives an empty selection from that list and wipes the
  paths — the same inert row, reached one step later.
  """
  @spec maybe_discover_calendars(map()) :: {:ok, map()} | {:error, %{discovery: String.t()}}
  def maybe_discover_calendars(%{provider: provider} = attrs)
      when provider in @caldav_provider_strings do
    case attrs[:calendar_list] do
      [_entry | _rest] -> {:ok, attrs}
      _no_selection -> discover_selection(attrs)
    end
  end

  def maybe_discover_calendars(attrs), do: {:ok, attrs}

  defp discover_selection(%{provider: provider} = attrs) do
    case discover_caldav_calendars(attrs) do
      {:ok, [_calendar | _rest] = calendars} ->
        selected = Enum.map(calendars, &%{&1 | selected: true})
        {:ok, Map.merge(attrs, Selection.calendar_list_attrs(selected))}

      {:ok, []} ->
        Logger.warning("Refusing to save a CalDAV connection that discovered no calendars",
          provider: provider,
          user_id: attrs[:user_id]
        )

        {:error,
         %{
           discovery:
             dgettext(
               "integrations_calendar",
               "No calendars were discovered. Create a calendar on your server first, or check your credentials and try again."
             )
         }}

      {:error, message} ->
        {:error, %{discovery: message}}
    end
  end

  # Internal helper that returns the standardized calendars for
  # CalDAV/Radicale. Production callers pass atom-keyed attrs from
  # Creation.prepare_attrs/2, which always carries :user_id — routed through
  # discover_calendars/3 so this pre-discovery is metered like every other
  # discovery call.
  @spec discover_caldav_calendars(map()) :: {:ok, [CalendarEntry.t()]} | {:error, String.t()}
  defp discover_caldav_calendars(%{provider: provider} = attrs) do
    # Built explicitly rather than passing `attrs` through: `discover_calendars/3`
    # declares the exact config shape it accepts, and handing it the whole
    # creation-attrs map (which carries `:user_id`, `:name` and more) breaks
    # that contract.
    client_config = %{
      base_url: attrs[:base_url],
      username: attrs[:username],
      password: attrs[:password],
      calendar_paths: attrs[:calendar_paths] || []
    }

    with {:ok, provider_atom} <- ProviderConfig.parse_known(provider),
         {:ok, calendars} <-
           discover_calendars(provider_atom, client_config, actor: {:user, attrs[:user_id]}) do
      {:ok, DiscoveryService.standardize_calendar_data(calendars, provider_atom)}
    else
      {:error, reason} -> {:error, format_discovery_error(reason)}
    end
  end

  # A rate-limit refusal is already a finished, user-facing sentence ("You've
  # reached the limit of N …"). Running it through `classify_and_format/3`
  # would replace it with a generic provider error and drop the only guidance
  # the user can act on, so the message passes through untouched; only the
  # category is restated in this function's vocabulary.
  defp credentials_discovery_error({:error, {:discovery, {:rate_limited, message}}}, _p, _atom),
    do: {:error, {:rate_limit, message}}

  # `discover_calendars/3` leaves `ConnectionProbe`'s `:unattributable`
  # refusal tagged rather than flattening it — build the user-facing text
  # here, the caller-facing edge for this flow.
  defp credentials_discovery_error({:error, {:discovery, :unattributable}}, _p, _atom),
    do:
      {:error,
       {:unknown,
        dgettext(
          "integrations_calendar",
          "Calendar discovery could not be attributed to your account. Please try again."
        )}}

  # `validate_config/1` hands back a raw reason, so this is the one place the
  # provider error is classified and formatted.
  defp credentials_discovery_error({:error, {:validation, reason}}, _provider, provider_atom),
    do:
      {:error,
       ErrorHandler.classify_and_format(reason, provider_atom, %{operation: "validation"})}

  # Already classified and formatted by `discover_calendars/3` — passed
  # straight through. Formatting it a second time would mean re-deriving the
  # category from a message that has been through gettext, which only ever
  # worked because the English wording happened to contain the same keywords.
  defp credentials_discovery_error(
         {:error, {:discovery, {category, message}}},
         _provider,
         _provider_atom
       )
       when is_atom(category) and is_binary(message),
       do: {:error, {category, message}}

  defp credentials_discovery_error({:error, {:discovery, reason}}, _provider, provider_atom),
    do:
      {:error, ErrorHandler.classify_and_format(reason, provider_atom, %{operation: "discovery"})}

  defp credentials_discovery_error({:error, :unknown_provider}, provider, _provider_atom),
    do:
      {:error,
       {:config,
        dgettext("integrations_calendar", "Unknown provider: %{provider}", provider: provider)}}

  defp resolve_provider_atom(p) do
    case ProviderRegistry.validate_provider(p) do
      {:ok, provider_atom} -> {:ok, provider_atom}
      {:error, _reason} -> {:error, :unknown_provider}
    end
  end

  defp exports_discovery?(provider_module) do
    Code.ensure_loaded?(provider_module) and
      function_exported?(provider_module, :discover_calendars_for_integration, 1)
  end

  # The discovery callbacks are optional, and the family checks around each
  # call decide which providers have them. The type checker sees every
  # registered provider at these calls, the Debug and Demo ones too, so
  # apply/3 keeps it from flagging those that omit them.
  # credo:disable-for-next-line Credo.Check.Refactor.Apply
  defp call_discovery(provider_module, callback, args), do: apply(provider_module, callback, args)

  defp provider_module_for(provider_atom) do
    case ProviderRegistry.get_provider(provider_atom) do
      {:ok, mod} -> {:ok, mod}
      {:error, _reason} -> {:error, :unknown_provider}
    end
  end

  # Wraps an already-persisted CalDAV or Exchange integration's
  # `discover_calendars_for_integration/1` callback in the same
  # rate-limit/cache funnel `discover_calendars/3` uses for raw credentials.
  # The provider callback itself stays pure I/O (decrypts credentials, builds
  # its config, calls `new/1` + `discover_calendars/1`); metering/caching the
  # whole callback call rather than reaching inside it keeps each provider's
  # own config-building (some decrypt, Nextcloud also standardizes) out of
  # this module.
  #
  # Cache key is the integration's id rather than its credentials: every
  # caller here always passes `force_refresh: true` (a "refresh calendar
  # list" always wants a fresh network fetch), so the cache is invalidated
  # before every compute and only ever coalesces truly concurrent calls for
  # the same integration.
  defp metered_integration_discovery(provider_atom, provider_module, integration) do
    cache_key = {provider_atom, integration.id}
    actor = {:user, integration.user_id}

    probe_and_cache(cache_key, actor, true, fn ->
      ErrorHandler.with_error_handling(
        provider_atom,
        fn -> provider_module.discover_calendars_for_integration(integration) end,
        %{operation: "calendar_discovery"}
      )
    end)
  end

  # Shared cache/invalidate plumbing for both `discover_calendars/3` (raw
  # credentials) and `metered_integration_discovery/3` (a persisted
  # integration) — the two only differ in the cache key and the compute
  # closure, so both funnel through here rather than duplicating the
  # get_or_compute/invalidate dance.
  defp probe_and_cache(cache_key, actor, force_refresh?, compute) do
    if force_refresh? do
      DiscoveryCache.invalidate(cache_key)
    end

    case DiscoveryCache.get_or_compute(cache_key, fn -> run_probe(actor, compute) end) do
      {:ok, [_calendar | _rest]} = result ->
        result

      result ->
        # Never retain transient failures: a single network blip would
        # otherwise block rediscovery for the whole TTL. Nor an empty
        # discovery: `maybe_discover_calendars/1` refuses it with advice to
        # create a calendar and try again, and a cached empty answer would
        # refuse that retry for the whole TTL too.
        DiscoveryCache.invalidate(cache_key)
        result
    end
  end

  # Charges `actor` before ever touching the network, through
  # `ConnectionProbe` — the same choke point every other connection test
  # goes through, under the `:discovery` bucket rather than any one
  # provider's own bucket. Runs inside the cache-compute closure (only
  # called by `DiscoveryCache.get_or_compute/2` on a miss), so a cache hit
  # never draws from the budget.
  defp run_probe(actor, compute) do
    ConnectionProbe.probe(%ConnectionProbe.Request{
      scope: :interactive,
      actor: actor,
      bucket: :discovery,
      # What the organiser pressed was "Find calendars", not "Test connection".
      action: :discovery,
      # Deliberately nothing to validate here — the discovery config's own
      # shape is checked by the provider module before `new/1` is called.
      validate: fn -> :ok end,
      run: compute
    })
  end

  # `provider_module` is a runtime-resolved variable, so this dispatch is
  # already dynamic — no `apply/3` (and no Credo suppression) needed to keep
  # the compiler from expecting non-caldav provider modules (debug/demo/nil)
  # to implement the optional `discover_calendars/1` callback; the
  # `caldav_based?` gate below filters them out before this is ever called
  # on one.
  # `verify_ssl` reaches discovery only when a caller passes it. It is not part
  # of the CalDAV forms, which have no such control and rely on the schema's
  # `true` default; the Exchange connection form does offer it, because an
  # on-premises Exchange behind a self-signed certificate is the ordinary case
  # rather than the exception, and discovery runs before the integration whose
  # column would otherwise carry the setting exists. `delegated_mailboxes` is
  # carried the same way, for the same reason. `known_calendars` is the
  # calendar list of an integration being reconnected (see
  # `put_known_calendars/3`).
  defp credentials_config(provider_atom, url, username, password, opts) do
    config = %{base_url: url, username: username, password: password}

    config
    |> put_verify_ssl(opts)
    |> put_delegated_mailboxes(opts)
    |> put_known_calendars(provider_atom, opts)
  end

  defp put_verify_ssl(config, opts) do
    case Keyword.fetch(opts, :verify_ssl) do
      {:ok, verify_ssl} when is_boolean(verify_ssl) -> Map.put(config, :verify_ssl, verify_ssl)
      _not_given -> config
    end
  end

  # The other mailboxes an Exchange login should also be searched for
  # calendars. Left out when none are given, so the CalDAV families' config
  # stays exactly what it was.
  defp put_delegated_mailboxes(config, opts) do
    case Keyword.get(opts, :delegated_mailboxes, []) do
      [_first | _rest] = mailboxes -> Map.put(config, :delegated_mailboxes, mailboxes)
      _none -> config
    end
  end

  # The calendars a CalDAV-family integration already lists, so that its
  # delegated calendars are kept unless the server says they are gone
  # (`CalDAV.ProxyDiscovery`). Only the CalDAV families take the key: an
  # Exchange client refuses a key it does not declare.
  defp put_known_calendars(config, provider_atom, opts) do
    known = Keyword.get(opts, :known_calendars) || []

    if known != [] and ProviderConfig.caldav_based?(provider_atom),
      do: Map.put(config, :known_calendars, known),
      else: config
  end

  # The two credentialed families discover through different shapes. A CalDAV
  # provider's `new/1` answers a client struct the pipe hands straight on; an
  # EWS provider's answers `{:ok, config}`, and its `discover_calendars/1`
  # takes the config map itself. Piping an EWS `new/1` into
  # `discover_calendars/1` would hand it a tuple, so the two are dispatched
  # apart rather than through one pipeline that happens to fit only one of them.
  # `:skip_breaker` rides on the config into the client each family builds,
  # since the providers' `discover_calendars/1` take no options.
  defp with_breaker_opt(config, opts) do
    if Keyword.get(opts, :skip_breaker, false),
      do: Map.put(config, :skip_breaker, true),
      else: config
  end

  defp dispatch_discovery(provider_atom, config) do
    cond do
      ProviderConfig.caldav_based?(provider_atom) ->
        {:ok, provider_module} = provider_module_for(provider_atom)
        call_discovery(provider_module, :discover_calendars, [provider_module.new(config)])

      ProviderConfig.ews?(provider_atom) ->
        {:ok, provider_module} = provider_module_for(provider_atom)
        call_discovery(provider_module, :discover_calendars, [config])

      true ->
        {:error,
         dgettext("integrations_calendar", "Unsupported provider: %{provider}",
           provider: provider_atom
         )}
    end
  end

  # `discover_calendars/3`'s classified shape (and `ConnectionProbe`'s
  # `{:rate_limited, message}`): the message is already user-facing and
  # localised, and this pre-discovery has no use for the category. Raw
  # provider errors never reach here any more — they are classified and
  # formatted at the `discover_calendars/3` boundary.
  defp format_discovery_error({_tag, message}) when is_binary(message), do: message

  # Everything the choke point can still refuse with bare: `:unattributable`,
  # and an unresolvable provider.
  defp format_discovery_error(_arg),
    do: dgettext("integrations_calendar", "Calendar discovery failed")
end
