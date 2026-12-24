defmodule Tymeslot.Integrations.Calendar.CalDAV.Discovery do
  @moduledoc """
  CalDAV server and calendar discovery domain.

  Owns the RFC 4791 principal-chasing protocol that locates a user's calendar
  collection on any compliant server — including those where the guessed
  discovery path fails. Also validates URLs for SSRF safety and rate-limits
  discovery operations before any network contact.

  ## Discovery Strategy

  1. Attempts the provider-specific guessed path (e.g., `/calendars/{user}/`).
  2. On `:not_found`, `:forbidden`, `:method_not_allowed`, `:server_error` or
     `:service_unavailable`,
     follows the full RFC 4791 chain:
     - PROPFIND the supplied base URL, then the origin root, until one answers
       with a `current-user-principal` href
     - PROPFIND principal URL → `calendar-home-set` href
     - PROPFIND calendar-home-set → calendar list
  3. Adds the calendars other people delegated to the account
     (`CalDAV.ProxyDiscovery`), best-effort: on a server without the proxy
     extension the account's own calendars come back unchanged. A
     rediscovery keeps the delegated calendars it already knew whose server
     did not answer.

  Callers receive `CalendarEntry` structs — never raw HTTP responses, XML, or
  intermediate maps.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Integrations.Calendar.CalDAV.{Base, Http, ProxyDiscovery, UrlBuilder, XmlHandler}
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Security.SsrfGuard
  alias Tymeslot.Security.UrlValidation

  require Logger

  # Errors that mean "this URL was not the right place to ask": the guessed
  # discovery path was wrong and the RFC 4791 chain is worth running, and
  # within that chain the next probe candidate is worth trying. One list rather
  # than three copies, because the three sites are answering the same question.
  #
  # `:method_not_allowed` belongs here for the same reason `:not_found` does:
  # a 405 is what a PROPFIND draws at a URL that exists but is not DAV-mounted
  # (a service root, or a reverse proxy answering unknown methods itself), so
  # the address was wrong rather than the credentials.
  #
  # Everything else ends the walk where it stands. `:unauthorized` in
  # particular must not advance: the credentials are wrong, no URL can fix
  # that, and re-presenting a rejected login to a server that locks accounts
  # out makes the user's situation worse rather than better.
  @wrong_url_errors [
    :not_found,
    :forbidden,
    :method_not_allowed,
    :server_error,
    :service_unavailable
  ]

  # SSRF guard for outbound discovery/test-connection PROPFINDs.
  #
  # Mirrors the persistence posture in `CalendarIntegrationSchema`: an
  # authenticated user must not be able to drive server-side requests at
  # internal hosts (169.254.169.254, 10.x, loopback, link-local) during
  # Discover/Test any more than they can save such a URL. Plain HTTP for public
  # hosts is still rejected via `enforce_https_for_public`, except for a host on
  # an internal name once private addresses are allowed.
  #
  # `opts[:allow_private_ips]` lets a trusted in-process caller (e.g. the live
  # CalDAV integration test against a local Baikal container) bypass the
  # private-IP block. It otherwise defaults to the operator's
  # `ALLOW_PRIVATE_IPS_FOR_CALENDAR` opt-out (false in production), so every
  # request originating from a user-supplied URL — the only path that matters
  # for SSRF — keeps the same posture as persistence.
  defp url_validation_opts(opts) do
    # A private address comes back as a reason, not a sentence, so the
    # connection test can name it in the owner's language
    # (`ErrorMessages.specific_message/2`).
    base = [
      enforce_https_for_public: true,
      block_private_ips: true,
      private_ip_error_message: :private_address
    ]

    allow_private = Keyword.get(opts, :allow_private_ips, SsrfGuard.allow_private_for_calendar?())

    if allow_private do
      Keyword.merge(base, block_private_ips: false, internal_names_local: true)
    else
      base
    end
  end

  @doc """
  Tests connectivity to a CalDAV server.

  Attempts to reach the provider-specific discovery path. If the answer says
  the path was wrong rather than the credentials (`:not_found`, `:forbidden`,
  `:method_not_allowed`, `:server_error`), falls back to the full RFC 4791
  chain, which verifies credentials are valid even when the guessed path is
  wrong (e.g., Zimbra).

  `:max_attempts` in `opts` bounds how often each request of that chain is
  sent, as in `Http.propfind/4`.

  Pure I/O: rate limiting the connection test is the caller's job
  (`Tymeslot.Integrations.Calendar.Connection.test_connection/2`, through
  `ConnectionProbe`), not this module's: that path already charges a token, so
  charging one here as well would charge one click twice.
  """
  @spec test_connection(Base.client(), keyword()) ::
          {:ok, String.t()} | {:error, Base.error_reason()}
  def test_connection(client, opts) do
    with :ok <- UrlValidation.validate_http_url(client.base_url, url_validation_opts(opts)) do
      discovery_url = UrlBuilder.build_discovery_url(client)

      result =
        case Http.propfind(discovery_url, client.username, client.password,
               depth: "0",
               max_attempts: 1
             ) do
          {:ok, %Req.Response{}} ->
            :ok

          {:error, reason} when reason in @wrong_url_errors ->
            Logger.debug(
              "CalDAV discovery path unavailable; verifying via full RFC 4791 discovery",
              reason: reason,
              base_url: client.base_url
            )

            # Run the complete principal → calendar-home-set → calendar-list
            # chain rather than a credentials-only probe, so a passing test
            # proves calendars are actually reachable. iCloud's principal probe
            # returns 207 even when the guessed path 403s, so a probe that
            # stopped at `current-user-principal` reported success on a
            # connection that could not list any calendars.
            case discover_via_rfc4791(client, Keyword.take(opts, [:max_attempts])) do
              {:ok, _calendars} -> :ok
              {:error, _reason} = error -> error
            end

          {:error, _reason} = error ->
            error
        end

      normalise_test_result(result, client)
    end
  end

  # Radicale returns 403 for auth failures; re-tag so callers treat it as a
  # credential error rather than a permissions error. Every other error passes
  # through unchanged.
  defp normalise_test_result(:ok, _client),
    do: {:ok, dgettext("integrations_calendar", "CalDAV connection successful")}

  defp normalise_test_result({:error, :forbidden}, %{provider: :radicale}),
    do: {:error, :unauthorized}

  defp normalise_test_result({:error, reason}, _client), do: {:error, reason}

  @doc """
  Discovers available calendars on the CalDAV server.

  Validates the server URL for SSRF safety before any network contact.
  Attempts the guessed discovery path first; on failure follows the full RFC
  4791 principal chain. Returns `CalendarEntry` structs.

  Pure I/O, like `test_connection/2`: rate limiting discovery is the caller's
  job (`Tymeslot.Integrations.Calendar.Discovery`), which already charges a
  token, so charging one here as well would charge one request twice.
  """
  @spec discover_calendars(Base.client(), keyword()) ::
          {:ok, [CalendarEntry.t()]} | {:error, Base.error_reason()}
  def discover_calendars(client, opts) do
    with :ok <- UrlValidation.validate_http_url(client.base_url, url_validation_opts(opts)) do
      with_discovery_breaker(client, opts, fn ->
        discovery_url = UrlBuilder.build_discovery_url(client)

        case Http.propfind(discovery_url, client.username, client.password, max_attempts: 1) do
          {:ok, %Req.Response{body: body}} ->
            with {:ok, own} <- parse_calendar_discovery(body, client) do
              {:ok, ProxyDiscovery.with_delegated(client, principal_lookup(client), own)}
            end

          {:error, reason} when reason in @wrong_url_errors ->
            Logger.debug(
              "CalDAV discovery path not found; falling back to RFC 4791 principal discovery",
              reason: reason,
              base_url: client.base_url
            )

            with {:ok, principal_href} <- probe_current_user_principal(client),
                 {:ok, own} <- calendars_from_principal(client, principal_href) do
              {:ok, ProxyDiscovery.with_delegated(client, {:ok, principal_href}, own)}
            end

          # The only listing that grows with the number of events is a calendar
          # collection's, so an address past the budget is almost always one
          # calendar rather than the account: say so, with the address.
          {:error, :response_too_large} ->
            {:error, {:calendar_listing_too_large, display_url(client.base_url)}}

          {:error, reason} ->
            {:error, reason}
        end
      end)
    end
  end

  @doc """
  The addresses the server counts as the connected account's own: the
  principal's `calendar-user-address-set` (RFC 6638 §2.4.1), the preferred one
  first. See `XmlHandler.parse_calendar_user_address_set/1`.

  Follows the same principal probe discovery does, against a client that is
  already connected, so the URL has passed validation once and is not checked
  again here.
  """
  @spec calendar_user_addresses(Base.client()) ::
          {:ok, [String.t(), ...]} | {:error, Base.error_reason()}
  def calendar_user_addresses(client) do
    with {:ok, principal_href} <- probe_current_user_principal(client),
         {:ok, %Req.Response{body: body}} <-
           Http.propfind(
             UrlBuilder.build_calendar_url(client.base_url, principal_href),
             client.username,
             client.password,
             body: XmlHandler.build_propfind_request(properties: [:calendar_user_address_set]),
             depth: "0"
           ) do
      XmlHandler.parse_calendar_user_address_set(body)
    end
  end

  @doc """
  The href of the connected account's principal (`DAV:current-user-principal`,
  RFC 5397), found by the probe discovery uses: the URL as supplied, then the
  origin root. Read by address book discovery (`Tymeslot.Contacts.CardDAV`),
  which starts from the same principal.
  """
  @spec current_user_principal(Base.client()) :: {:ok, String.t()} | {:error, term()}
  def current_user_principal(client), do: probe_current_user_principal(client)

  # Full RFC 4791 discovery chain, for the connection test:
  #   1. PROPFIND a probe URL → current-user-principal href
  #   2. PROPFIND principal URL → calendar-home-set href
  #   3. PROPFIND calendar-home-set → calendar list
  defp discover_via_rfc4791(client, http_opts) do
    with {:ok, principal_href} <- probe_current_user_principal(client, http_opts) do
      calendars_from_principal(client, principal_href, http_opts)
    end
  end

  # Where to ask for `current-user-principal`, in order.
  #
  # The URL the account owner supplied is asked first, because it is the only
  # place we have positive evidence a CalDAV server lives. On a server mounted
  # under a subpath (`https://host/caldav/`) it is also the *only* candidate
  # that answers at all — the origin root 404s. The origin root is the second
  # candidate, for servers that answer at `/` but not at whatever specific
  # collection URL was pasted.
  #
  # A base URL that already *is* the origin root collapses to a single
  # candidate, so the common case costs one principal probe, not two.
  defp principal_probe_urls(client) do
    as_supplied = String.trim_trailing(client.base_url, "/") <> "/"

    Enum.uniq([as_supplied, UrlBuilder.build_calendar_url(client.base_url, "/")])
  end

  # The guessed path lists the calendars without learning the account's
  # principal, which the proxy step starts from. Only that optional step
  # needs it, so the step looks it up, once and within its own deadline: a
  # server slow to answer it must not hold up a listing that has already
  # succeeded.
  defp principal_lookup(client),
    do: fn -> probe_current_user_principal(client, max_attempts: 1) end

  defp probe_current_user_principal(client, http_opts \\ []) do
    probe_principal_candidates(principal_probe_urls(client), client, nil, http_opts)
  end

  # `first_error` is the failure from the *first* candidate, not the last: that
  # one is about the URL the account owner typed, which is the one they can act
  # on.
  defp probe_principal_candidates([], _client, first_error, _http_opts),
    do: {:error, first_error || :not_found}

  defp probe_principal_candidates([url | rest], client, first_error, http_opts) do
    case Http.propfind(
           url,
           client.username,
           client.password,
           [
             body: XmlHandler.build_propfind_request(properties: [:current_user_principal]),
             depth: "0"
           ] ++ http_opts
         ) do
      {:ok, %Req.Response{body: principal_xml}} ->
        case XmlHandler.parse_current_user_principal(principal_xml) do
          {:ok, principal_href} ->
            {:ok, principal_href}

          # A 207 carrying no principal: the server answered, but not about a
          # CalDAV principal. Means the same as a 404 for our purposes.
          {:error, reason} ->
            probe_principal_candidates(rest, client, first_error || reason, http_opts)
        end

      {:error, reason} when reason in @wrong_url_errors ->
        Logger.debug("CalDAV principal probe found nothing; trying the next candidate",
          reason: reason,
          probe_url: display_url(url)
        )

        probe_principal_candidates(rest, client, first_error || reason, http_opts)

      {:error, _reason} = error ->
        error
    end
  end

  # Reached only once a principal probe has succeeded, which is itself proof
  # the server accepted the credentials. A missing resource from here on is
  # therefore about where the calendars live rather than who the user is, and
  # is reported as such: a bare `:not_found` sends the account owner back to
  # re-check the credentials already known to be correct.
  defp calendars_from_principal(client, principal_href, http_opts \\ []) do
    principal_url = UrlBuilder.build_calendar_url(client.base_url, principal_href)

    with {:ok, %Req.Response{body: home_xml}} <-
           Http.propfind(
             principal_url,
             client.username,
             client.password,
             [
               body: XmlHandler.build_propfind_request(properties: [:calendar_home_set]),
               depth: "0"
             ] ++ http_opts
           ),
         {:ok, home_href} <- XmlHandler.parse_calendar_home_set(home_xml),
         home_url = UrlBuilder.build_calendar_url(client.base_url, home_href),
         {:ok, %Req.Response{body: cal_xml}} <-
           Http.propfind(home_url, client.username, client.password, http_opts) do
      parse_calendar_discovery(cal_xml, client)
    else
      {:error, :not_found} ->
        {:error, {:calendar_home_not_found, display_url(client.base_url)}}

      {:error, _reason} = error ->
        error
    end
  end

  # Never echo a URL's userinfo back to the account owner or into the logs: a
  # password typed into the server-URL field would otherwise ride along in a
  # flash message.
  defp display_url(url) do
    case URI.parse(url) do
      %URI{userinfo: nil} -> url
      parsed -> URI.to_string(%{parsed | userinfo: nil})
    end
  end

  defp parse_calendar_discovery(xml_body, _client) do
    XmlHandler.parse_calendar_discovery(xml_body)
  end

  defp with_discovery_breaker(client, opts, fun) when is_function(fun, 0) do
    {provider, host} =
      CalendarCircuitBreaker.client_key(Map.get(client, :provider, :caldav), client.base_url)

    opts =
      opts
      |> Keyword.put(:host, host)
      |> Keyword.put_new(:skip_breaker, Map.get(client, :skip_breaker, false))

    case CalendarCircuitBreaker.with_breaker(provider, opts, fun) do
      {:error, :circuit_breaker_error} = error ->
        # The breaker folds a non-local exit from the discovery call (the
        # breaker process dying between calls, or the discovery task exiting)
        # into this sentinel. Callers running discovery inside an async task
        # (onboarding's CalDAV step) rely on the crash-recovery path, so exit
        # here rather than let it flatten into an ordinary discovery error.
        exit(error)

      other ->
        other
    end
  end
end
