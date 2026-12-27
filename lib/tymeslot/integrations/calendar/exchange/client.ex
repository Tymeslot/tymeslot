defmodule Tymeslot.Integrations.Calendar.Exchange.Client do
  @moduledoc """
  EWS transport.

  The only module in the Exchange stack that communicates with the HTTP
  client; everything above it works with parsed documents and typed errors
  rather than `Req.Response` structs, mirroring the boundary
  `Tymeslot.Integrations.Calendar.CalDAV.Http` draws. The error vocabulary is
  that module's too, so the sync layer needs no per-provider dialect, with one
  exception: a 404. Every EWS request goes to the one endpoint, and an item,
  folder or mailbox that is not there is named by a response code inside a 200.
  So a 404 comes from a proxy or an address EWS has left, says nothing about
  what was asked for, and is `:endpoint_not_found`, never `:not_found`.

  EWS answers a SOAP fault with HTTP 500 as a matter of course (a malformed
  request body produces exactly that), so a 500 is parsed for a fault before
  it is treated as a server error. A fault can also arrive with HTTP 200, so
  every parsed body is checked for one either way.

  Credentials never reach an error term or a log line: the Basic
  authorization header is built here and nothing that carries it is logged,
  and the endpoint is logged as scheme and host only, which drops any userinfo
  a base URL might carry.

  ## Every request passes through a circuit breaker

  This is the one place an EWS request is issued, so it is the one place the
  breaker has to be applied; a seam higher up would leave whichever operation
  forgot to use it hammering a dead server. The CalDAV family wraps at its
  operation modules only because it needs an opt-out for the offline queue's
  replay, and nothing here has an equivalent.

  The breaker is keyed by **host**, not by provider, exactly as the CalDAV
  family keys its own. Exchange is self-hosted, so one organiser's unreachable
  server says nothing about anyone else's, and a provider-wide breaker would
  let a single broken deployment stop every Exchange sync on the node.

  Which failures count is `Tymeslot.Infrastructure.BreakerOutcome`'s decision
  rather than this module's, and the split falls where the error vocabulary
  above already puts it: `:timeout`, `:network_error`, `:rate_limited` and
  `:server_error` say the server is unwell and trip the breaker, while
  `:unauthorized`, `:forbidden`, `:endpoint_not_found`, `:tls_error`, a
  `{:soap_fault, _}` and an `{:unexpected_status, _}` describe one integration's
  credentials, endpoint or request and leave breaker state untouched. So does a
  fault asking the caller to wait: a `{:rate_limited, seconds}` is one mailbox
  over its own throttling budget, whether or not the fault named the wait, and
  `:server_unresponsive` is one mailbox's store or directory. The bare
  `:rate_limited` is an HTTP 429, which says nothing of whose budget ran out.
  Tripping a shared breaker on one integration's failures would let one
  organiser's wrong password stop the syncs of everyone else on the same server.
  """

  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.ResponseTooLargeError
  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Integrations.Calendar.Exchange.ClientConfig
  alias Tymeslot.Integrations.Calendar.Exchange.Soap
  alias Tymeslot.Integrations.Calendar.Shared.HttpLogging
  alias Tymeslot.Integrations.Shared.ProviderBreakers

  require Logger

  @typedoc """
  A connected client as `Exchange.Provider` builds it.

  A struct so that the password it carries is masked wherever the client is
  inspected; see `ClientConfig`. Nothing below this module matches on the
  struct itself, only on the fields it needs, so a caller handing over a bare
  client-shaped map still works.
  """
  @type config :: ClientConfig.t()

  @type error_reason ::
          :unauthorized
          | :forbidden
          | :endpoint_not_found
          | :timeout
          | :rate_limited
          | Soap.wait()
          | :server_error
          | :network_error
          | :tls_error
          | :malformed_xml
          | :response_too_large
          | :circuit_open
          | :circuit_breaker_error
          | {:soap_fault, String.t()}
          | {:unexpected_status, pos_integer()}

  # Statuses whose meaning is fixed, shared with the CalDAV classifier but for
  # the 404 (see the moduledoc). Everything else is a 5xx (a server error, or a
  # fault when it is a 500) or falls through to `{:unexpected_status, status}`.
  @status_reasons %{
    401 => :unauthorized,
    403 => :forbidden,
    404 => :endpoint_not_found,
    408 => :timeout,
    429 => :rate_limited
  }

  # Matches the CalDAV read path. Exchange sync runs in an Oban worker, so no
  # user waits on this, and a mailbox with a busy calendar folder can take a
  # while to answer a CalendarView.
  @default_timeout 30_000

  # The receive timeout starts afresh with every chunk, so the whole answer has
  # a limit of its own: after half a minute of preparing it, a server can still
  # send the largest answer accepted (`@max_response_bytes`) at under 1 Mbit/s.
  # A sync holds a slot of the queue that also writes bookings to calendars, so
  # it cannot wait for a server that only trickles.
  @default_answer_timeout 120_000

  # Every EWS response is parsed whole, so it gets a budget well under the
  # HTTP client's general default. The one answer with no natural size is a
  # single item's notes (`Requests.get_item_body/1`), the whole HTML body. A
  # batched `GetItem` (100 items, `Requests.get_item/1`) names a dozen short
  # properties and leaves the bodies out: 8 MB averages about 80 KB an item.
  # That average is not a per-item limit: a batch over budget is halved and
  # retried by `ItemDiscovery.fetch_items/2`, so only a single item larger
  # than 8 MB on its own is refused. The other operations
  # ask for ids or a free/busy view and stay far below it: a `FindItem`
  # window at the default 1000-item `FindCountLimit` is about 0.4 MB, a
  # `SyncFolderItems` page of 512 changes about 0.25 MB.
  @max_response_bytes 8 * 1024 * 1024

  @doc """
  Sends one EWS operation and returns the parsed response document.

  `body` is the operation element, as `Exchange.Requests` or
  `Exchange.WriteRequests` builds it; wrapping it in the SOAP envelope is this
  function's job.

  Answers `{:error, :circuit_open}` without touching the network while the
  host's breaker is open (see the moduledoc).
  """
  @spec call(config(), String.t()) :: {:ok, Soap.document()} | {:error, error_reason()}
  def call(%{base_url: url} = config, body) when is_binary(url) do
    # Both are built before the breaker is consulted. `headers/1` raises on an
    # incomplete credential, and that has to stay a raise: the breaker rescues
    # an exception out of the protected function and hands back an ordinary
    # error tuple, which would turn a configuration fault into something the
    # caller reads as a transport failure.
    headers = headers(config)
    options = options(config)
    envelope = Soap.envelope(body)

    with_breaker(url, Map.get(config, :skip_breaker, false), fn ->
      post(url, envelope, headers, options)
    end)
  end

  defp post(url, envelope, headers, options) do
    case Config.http_client_module().post(url, envelope, headers, options) do
      {:ok, %Req.Response{status: 200, body: response_body}} ->
        Soap.parse(response_body)

      {:ok, %Req.Response{status: 500, body: response_body}} ->
        soap_fault_or_server_error(response_body)

      {:ok, %Req.Response{status: status, body: response_body}} ->
        status_error(status, response_body, url)

      {:error, reason} ->
        transport_error(reason, url)
    end
  end

  # A base URL with no parseable host resolves to a nil host, which
  # `CalendarCircuitBreaker.with_breaker/3` answers with the provider-level
  # breaker rather than by running unprotected.
  defp with_breaker(url, skip_breaker, fun) do
    host = ProviderBreakers.host_from_base_url(url)

    CalendarCircuitBreaker.with_breaker(:exchange, [host: host, skip_breaker: skip_breaker], fun)
  end

  # A 500 carrying anything other than a fault is the server failing without
  # saying why in SOAP terms: an IIS or reverse-proxy error page, or an
  # envelope with no fault in it. Both are `:server_error` rather than
  # `:malformed_xml` or `{:unexpected_status, 500}`, because what the caller
  # can act on is the same in either case and the status is what said so.
  defp soap_fault_or_server_error(body) do
    # `log: false`: this body is parsed only to look for a fault, so one that
    # is not XML is the expected shape of a proxy error page rather than an
    # anomaly, and a parse warning would describe a status failure.
    case Soap.parse(body, log: false) do
      {:ok, _no_fault} -> {:error, :server_error}
      {:error, :malformed_xml} -> {:error, :server_error}
      {:error, _reason} = fault -> fault
    end
  end

  defp status_error(status, _body, _url) when is_map_key(@status_reasons, status),
    do: {:error, Map.fetch!(@status_reasons, status)}

  defp status_error(status, _body, _url) when status >= 500, do: {:error, :server_error}

  # An unmodelled status reaches the operator as a code and nothing else unless
  # it is logged here; the provider collapses every non-auth failure into one
  # user-facing sentence. The body carries the server's own explanation, and a
  # bare 415 covers a dozen causes: an EWS endpoint behind IIS or a reverse
  # proxy answers one with an HTML page saying which.
  defp status_error(status, body, url) do
    Logger.warning("Exchange EWS request returned an unhandled status",
      endpoint: HttpLogging.loggable_url(url),
      status: status,
      body: HttpLogging.body_excerpt(body, url)
    )

    {:error, {:unexpected_status, status}}
  end

  defp transport_error(%Mint.TransportError{reason: :timeout}, _url), do: {:error, :timeout}

  # The HTTP client abandoned the body at the budget above. Not a network
  # failure: the server answered, and would answer the same way again.
  defp transport_error(%ResponseTooLargeError{}, _url), do: {:error, :response_too_large}
  defp transport_error(%Req.TransportError{reason: :timeout}, _url), do: {:error, :timeout}
  defp transport_error(%Mint.HTTPError{reason: :timeout}, _url), do: {:error, :timeout}

  # A refused certificate is told apart from every other transport failure
  # because it is the one an account owner can act on, and the action is not
  # the one `:network_error` suggests. An on-premises Exchange behind a
  # self-signed or internal-CA certificate is the ordinary case for this
  # provider, and the connection form carries a control for exactly it, so
  # answering "check your network connection and server URL" points away from
  # the fix. Both structs are matched: Req wraps Mint's, and which one surfaces
  # depends on where in the stack the handshake failed.
  defp transport_error(%Mint.TransportError{reason: {:tls_alert, _alert}}, _url),
    do: {:error, :tls_error}

  defp transport_error(%Req.TransportError{reason: {:tls_alert, _alert}}, _url),
    do: {:error, :tls_error}

  defp transport_error(reason, url) do
    Logger.warning("Exchange EWS request failed",
      endpoint: HttpLogging.loggable_url(url),
      error: error_label(reason)
    )

    {:error, :network_error}
  end

  # The exception itself is never inspected whole: `SsrfBlockedError` and
  # `ResponseTooLargeError` both carry the request URL, which is the one place
  # a credential could still be hiding. The struct name plus its `:reason`
  # says everything the operator needs and can carry nothing else.
  defp error_label(%module{reason: reason}),
    do: "#{inspect(module)}: #{LogFormat.reason(reason)}"

  defp error_label(%module{}), do: inspect(module)

  # Unreachable today: `HTTPClient` returns only exception structs. It stays
  # because without it a non-struct term would raise `FunctionClauseError` from
  # inside the error handler itself, turning a recoverable network failure into
  # an Oban crash.
  defp error_label(other), do: LogFormat.reason(other)

  defp headers(%{username: username, password: password})
       when is_binary(username) and is_binary(password) do
    [
      {"Authorization", "Basic " <> Base.encode64("#{username}:#{password}")},
      {"Content-Type", "text/xml; charset=utf-8"},
      {"Accept", "text/xml"}
    ]
  end

  defp headers(_config) do
    raise ArgumentError, "Exchange credentials must be non-nil binaries"
  end

  defp options(config) do
    # An explicit fallback below rather than a default here: the field is
    # declared on `ClientConfig` and defaults to nil there, so a three-argument
    # `Map.get/3` would answer nil and never reach this module's own defaults.
    configured = Map.get(config, :request_timeout)

    [
      receive_timeout: configured || @default_timeout,
      request_timeout: configured || @default_answer_timeout,
      max_response_bytes: @max_response_bytes,
      # The EWS endpoint is a URL the user typed, so it gets the same
      # request-time SSRF validation and redirect refusal the CalDAV family
      # gets. An operator whose Exchange server genuinely sits on a private
      # network opts out through `:allow_private_ips_for_calendar`.
      ssrf_protect: true
    ] ++ tls_options(config)
  end

  # `verify_ssl: false` exists for the self-signed certificates on-premises
  # Exchange deployments routinely carry. It is opt-in per integration and
  # defaults to verifying. Nothing is passed at all in the default case:
  # `connect_options` makes Req abandon the shared Finch pool, and that is not
  # a price worth paying to say "verify as you already would".
  # sobelow_skip ["Config.TLSVerify"]
  defp tls_options(%{verify_ssl: false}),
    do: [connect_options: [transport_opts: [verify: :verify_none]]]

  defp tls_options(_config), do: []
end
