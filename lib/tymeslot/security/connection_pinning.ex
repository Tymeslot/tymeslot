defmodule Tymeslot.Security.ConnectionPinning do
  @moduledoc """
  Turns an SSRF-approved address into the request options that make the
  approval binding.

  Every SSRF verdict this application makes is about a *hostname*, resolved
  once by `Tymeslot.Security.DnsResolution`. Handing the URL string on to
  Req/Finch then resolves that same hostname a second time, independently, when
  the socket opens. Between the two answers a record with a short TTL can move
  from a public address to `127.0.0.1` or `169.254.169.254`: the classic
  DNS-rebinding bypass, which needs no redirect and which re-checking closer to
  the connect cannot close, because every resolve-then-connect design has the
  window.

  `pin/3` closes it by connecting to the address that was actually approved.
  The URL's host is replaced with that IP literal and `:hostname` is passed
  through to Mint, which uses it for TLS SNI and certificate verification, and
  `Tymeslot.Infrastructure.HTTPClient` sends it as the `Host` header — so a
  virtual-hosted target behind a CDN still routes, and a certificate is still
  checked against the name the user typed rather than against an IP.

  ## When pinning does not apply

  `pin/3` returns `:unpinned` rather than guessing, in four cases:

    * **No approved addresses.** Nothing was resolved to pin to — the caller
      validated by syntax alone (non-production, or an operator opt-out), so
      there is no verdict to make binding.
    * **The host is already an IP literal.** There is no name to rebind.
    * **A proxy applies to this request.** The socket opens to the proxy, and
      the proxy resolves the destination itself; rewriting the host would only
      change what we ask the proxy for.
    * **A `Req` test plug is configured.** No socket is opened at all.

  ## The proxy decision is made here, once

  Whether a proxy applies is a question about the *original* hostname: an
  operator's `NO_PROXY` names `internal.example.com` or `*.example.com`, never
  the address behind it. Pinning rewrites the host to an IP literal, so a
  second evaluation further down would ask that question of a string no bypass
  list can match, and a request the operator excluded from the proxy would go
  through it after all.

  So the decision is taken here and travels with the request: a pinned request
  carries `bypass_proxy: true`, which is not an instruction to skip a proxy
  that applies but the recorded verdict that none does — pinning happens only
  when none does. `Tymeslot.Infrastructure.HTTPClient` honours it rather than
  re-deriving anything from the rewritten URL. An unpinned request keeps its
  original hostname, so the client's own evaluation of it is still correct.

  ## Falling back to the other address family

  A pinned URL names one address, and an IP literal is only ever reached over
  its own family, so a host with no IPv4 route cannot reach a dual-stack server
  pinned to its IPv4 address. `request/4` therefore tries a second address, of
  the other family, when the first connection could not be opened.

  Both addresses come from the list the one SSRF verdict approved, and both
  attempts are pinned alike: the hostname is never resolved again, which would
  reopen the rebinding window.

  Only a reason that says no connection was opened counts
  (`t:Req.TransportError.t/0` with `:econnrefused`, `:enetunreach` or
  `:ehostunreach`). `:timeout` is not one: Req reports a connect that timed out
  and a server that accepted the request but was slow to answer identically, and
  repeating the second would deliver a webhook or create an event twice.
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.Infrastructure.ProxyConfig

  @type address :: :inet.ip_address()

  # The connection was never opened, so nothing of the request was sent.
  @not_connected [:econnrefused, :enetunreach, :ehostunreach]

  # This machine has no way to reach the address: no route to it, or no
  # support for or address of its family.
  @no_route [:enetunreach, :ehostunreach, :eaddrnotavail, :eafnosupport]

  @doc """
  Returns `{:ok, pinned_url, request_options}` when the request can be pinned
  to one of `addresses`, or `:unpinned` when it cannot.

  The returned options are ordinary `Tymeslot.Infrastructure.HTTPClient`
  options and merge with the caller's own. `options` is the caller's own list:
  only `:bypass_proxy` is read from it, so that a request already going direct
  is pinned rather than left unpinned by a proxy it will never use.
  """
  @spec pin(String.t(), [address()], keyword()) :: {:ok, String.t(), keyword()} | :unpinned
  def pin(url, addresses, options \\ [])

  def pin(_url, [], _options), do: :unpinned

  def pin(url, [address | _rest], options) do
    uri = URI.parse(url)

    cond do
      is_nil(uri.host) or uri.host == "" -> :unpinned
      ip_literal?(uri.host) -> :unpinned
      test_plug_configured?() -> :unpinned
      proxied?(url, options) -> :unpinned
      true -> {:ok, rewrite_host(uri, address), pin_options(uri.host)}
    end
  end

  # `bypass_proxy: true` is the pin's own verdict travelling with the request:
  # this URL was checked against the proxy configuration under its real
  # hostname and no proxy applies to it. Without it the client would ask the
  # same question again of the IP literal, where a `NO_PROXY` entry naming the
  # host cannot match.
  defp pin_options(hostname) do
    [connect_options: [hostname: hostname], bypass_proxy: true]
  end

  defp proxied?(url, options) do
    not Keyword.get(options, :bypass_proxy, false) and
      ProxyConfig.get_proxy_for_url(url) != nil
  end

  @doc """
  Sends a request pinned to one of `addresses`, calling `send_request` with the
  URL and options to send it with, and returns that function's result.

  `send_request` is called a second time, for the first approved address of the
  other family, when the first call's connection could not be opened (see the
  moduledoc). It is called at most twice, and only once when the request cannot
  be pinned.

  When the second address is out of this machine's reach the first error is
  returned: on a host with IPv4 only, that a server refused the connection says
  more than that the host has no IPv6.
  """
  @spec request(String.t(), [address()], keyword(), (String.t(), keyword() -> result)) :: result
        when result: {:ok, term()} | {:error, term()}
  def request(url, addresses, options, send_request) do
    case attempts(url, addresses, options) do
      [{url, options}] ->
        send_request.(url, options)

      [{url, options}, {fallback_url, fallback_options}] ->
        with {:error, %{reason: reason}} = error when reason in @not_connected <-
               send_request.(url, options),
             {:error, %{reason: reason}} when reason in @no_route <-
               send_request.(fallback_url, fallback_options) do
          error
        end
    end
  end

  # The first address of each family, as the request to send to it. A request
  # that cannot be pinned comes out the same for every address, and is one
  # attempt.
  defp attempts(url, [], options), do: [{url, options}]

  defp attempts(url, addresses, options) do
    addresses
    |> Enum.uniq_by(&tuple_size/1)
    |> Enum.map(&pin_request(url, [&1], options))
    |> Enum.uniq()
  end

  @doc """
  Applies `pin/3` to a request, returning the URL to call and the options to
  call it with. An unpinnable request comes back unchanged.

  `:connect_options` is merged one level deeper than the rest. It is a keyword
  list several callers already populate for reasons of their own — the
  Exchange client's `verify: :verify_none` for the self-signed certificates
  on-premises deployments carry, the custom video provider's connect timeout —
  and a flat merge would replace the caller's list with the pin's lone
  `:hostname`, silently reinstating certificate verification the operator
  turned off and dropping timeouts the caller budgeted for. The pin's own keys
  still win a collision: they are what makes the SSRF verdict binding.
  """
  @spec pin_request(String.t(), [address()], keyword()) :: {String.t(), keyword()}
  def pin_request(url, addresses, options) do
    case pin(url, addresses, options) do
      {:ok, pinned_url, pin_options} -> {pinned_url, merge_options(options, pin_options)}
      :unpinned -> {url, options}
    end
  end

  defp merge_options(options, pin_options) do
    Keyword.merge(options, pin_options, fn
      :connect_options, caller_connect, pin_connect -> Keyword.merge(caller_connect, pin_connect)
      _key, _caller, pinned -> pinned
    end)
  end

  # Whether `host` is already an IP address rather than a name.
  @spec ip_literal?(String.t()) :: boolean()
  defp ip_literal?(host) do
    unbracketed = host |> String.trim_leading("[") |> String.trim_trailing("]")

    case :inet.parse_address(to_charlist(unbracketed)) do
      {:ok, _address} -> true
      {:error, _reason} -> false
    end
  end

  # `URI.to_string/1` brackets a host containing colons itself, so an IPv6
  # address needs no bracketing here — adding it produces a doubly-bracketed
  # authority that nothing downstream parses.
  defp rewrite_host(uri, address) do
    URI.to_string(%{uri | host: address |> :inet.ntoa() |> to_string()})
  end

  defp test_plug_configured? do
    not is_nil(AppEnv.get_env(:tymeslot, :req_test_plug))
  end
end
