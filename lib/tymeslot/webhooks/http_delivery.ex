defmodule Tymeslot.Webhooks.HttpDelivery do
  @moduledoc """
  HTTP transport for webhook delivery with manual redirect following.

  Req's built-in redirect step is disabled so that each hop is independently
  re-validated by `Tymeslot.Webhooks.SsrfValidator` — a 3xx from a public
  host therefore cannot redirect the request to loopback or link-local
  ranges that the initial validation rejected. Sensitive request headers
  (`X-Tymeslot-Token`, `Authorization`) are stripped when a redirect crosses
  origins so they cannot leak to a third-party host.
  """

  require Logger

  alias Tymeslot.AppEnv
  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.Logging.HostLabel
  alias Tymeslot.Infrastructure.RedirectLocation
  alias Tymeslot.Infrastructure.RequestDeadline
  alias Tymeslot.Security.ConnectionPinning
  alias Tymeslot.Webhooks.SsrfValidator

  # How long a receiver may stay silent.
  @receive_timeout_ms 10_000

  # How long a whole delivery may take, every redirect included. A receiver
  # acknowledges with a short body, so one that starts within the receive
  # timeout is done long before this, even behind a redirect or two. The
  # `webhooks` queue has few slots and every customer shares them, so a
  # receiver that trickles its answer cannot be waited for. Read at runtime, so
  # a test can lower it instead of waiting it out.
  @default_delivery_timeout_ms 30_000
  @max_redirects 5

  @type response :: {:ok, integer(), term()} | {:error, atom() | term()}

  @doc """
  POSTs `body` to `url` with the given `headers`, following up to
  #{@max_redirects} redirects. The initial URL and each redirect hop are
  SSRF-validated. 301/302/303 redirects switch to GET (RFC 9110 §15.4);
  307/308 preserve the original method and body.

  The delivery as a whole, redirects included, has a deadline
  (`config :tymeslot, :webhook_delivery_timeout_ms`, 30 seconds by default),
  past which it is `{:error, :timeout}` as for a receiver that stays silent.

  Every hop connects to the address its own check approved, rather than letting
  the HTTP client resolve the hostname again — see
  `Tymeslot.Security.ConnectionPinning`.

  Pass `skip_initial_check: true` when the caller has already validated `url`
  with `SsrfValidator` immediately before this call, to avoid resolving DNS
  for the same host twice; pass the addresses that check approved as
  `:pin_addresses` alongside it, or the saved resolution is exactly the one the
  connect would otherwise have to redo. Redirect hops are always re-validated
  regardless.
  """
  @spec post(String.t(), binary(), list() | map(), keyword()) :: response()
  def post(url, body, headers, opts \\ []) do
    if Keyword.get(opts, :skip_initial_check, false) do
      addresses = Keyword.get(opts, :pin_addresses, [])
      deliver(url, addresses, body, headers)
    else
      case SsrfValidator.check_pinned(url) do
        {:ok, addresses} ->
          deliver(url, addresses, body, headers)

        {:error, {:unresolved, reason}} ->
          {:error, reason}

        {:error, _reason} ->
          {:error, :blocked_by_ssrf}
      end
    end
  end

  defp deliver(url, addresses, body, headers) do
    deadline = RequestDeadline.start(delivery_timeout_ms())
    deliver_with_redirects(url, addresses, :post, body, headers, {@max_redirects, deadline})
  end

  defp delivery_timeout_ms,
    do: AppEnv.get_env(:tymeslot, :webhook_delivery_timeout_ms, @default_delivery_timeout_ms)

  # `redirects_remaining` is a budget of redirects still followable, so it is
  # exhausted at -1, not at 0: the hop entered with 0 left is the last one this
  # module is allowed to make. See the hop-accounting note in
  # `Tymeslot.Infrastructure.RedirectLocation`, which the ICS feed fetcher and
  # the video reachability probe follow too.
  defp deliver_with_redirects(
         _url,
         _addresses,
         _method,
         _body,
         _headers,
         {redirects_remaining, _deadline}
       )
       when redirects_remaining < 0 do
    Logger.warning("Webhook delivery exceeded max redirects")
    {:error, :too_many_redirects}
  end

  defp deliver_with_redirects(url, addresses, method, body, headers, {_hops, deadline} = limits) do
    case perform_http_request(url, addresses, method, body, headers, deadline) do
      {:ok, status, _body, response_headers} when status in 300..399 ->
        follow_redirect(url, method, body, headers, response_headers, limits, status)

      {:ok, status, response_body, _headers} ->
        {:ok, status, response_body}

      {:error, _reason} = error ->
        error
    end
  end

  # 301/302/303 switch to GET and drop the body (RFC 9110 §15.4, matching what
  # browsers do); 307/308 preserve the original method and body.
  defp follow_redirect(from_url, method, body, headers, response_headers, limits, status) do
    with {:ok, next_url} <- RedirectLocation.next_url(response_headers, from_url),
         {:ok, next_addresses} <- SsrfValidator.check_pinned(next_url) do
      {next_method, next_body} = redirect_method(method, body, status)
      safe_headers = sanitise_headers_for_redirect(headers, from_url, next_url)
      {hops_left, deadline} = limits

      deliver_with_redirects(
        next_url,
        next_addresses,
        next_method,
        next_body,
        safe_headers,
        {hops_left - 1, deadline}
      )
    else
      {:error, :missing_location} ->
        Logger.warning("Webhook redirect missing Location header",
          from_host: host_label(from_url)
        )

        {:error, :redirect_missing_location}

      # The target did not resolve: a failed connection, retried as one.
      {:error, {:unresolved, reason}} ->
        {:error, reason}

      # Either an unfollowable Location (a non-HTTP scheme) or a hop the SSRF
      # re-check refused. Both are a redirect we will not chase.
      {:error, reason} ->
        Logger.warning("Webhook redirect blocked by SSRF protection",
          from_host: host_label(from_url),
          reason: reason
        )

        {:error, :blocked_redirect}
    end
  end

  # The host only: a webhook URL usually carries its secret in the path or query.
  defp host_label(url), do: HostLabel.label(URI.parse(url).host)

  defp redirect_method(_method, _body, status) when status in [301, 302, 303], do: {:get, nil}
  defp redirect_method(method, body, _status), do: {method, body}

  defp sanitise_headers_for_redirect(headers, from_url, next_url) do
    if same_origin?(from_url, next_url) do
      headers
    else
      Enum.reject(headers, fn
        {"X-Tymeslot-Token", _value} -> true
        {"Authorization", _value} -> true
        _other -> false
      end)
    end
  end

  defp same_origin?(url_a, url_b) do
    a = URI.parse(url_a)
    b = URI.parse(url_b)

    a.scheme == b.scheme and
      String.downcase(a.host || "") == String.downcase(b.host || "") and
      normalise_port(a.scheme, a.port) == normalise_port(b.scheme, b.port)
  end

  defp normalise_port("https", nil), do: 443
  defp normalise_port("http", nil), do: 80
  defp normalise_port(_scheme, port), do: port

  defp perform_http_request(url, addresses, :post, body, headers, deadline) do
    send_pinned(
      url,
      addresses,
      deadline,
      &Config.http_client_module().post(&1, body, headers, &2)
    )
  end

  defp perform_http_request(url, addresses, :get, _body, headers, deadline) do
    send_pinned(url, addresses, deadline, &Config.http_client_module().get(&1, headers, &2))
  end

  defp send_pinned(url, addresses, deadline, send_request) do
    with {:ok, timeouts} <- RequestDeadline.timeouts(deadline, @receive_timeout_ms) do
      url
      |> ConnectionPinning.request(addresses, [redirect: false] ++ timeouts, send_request)
      |> normalise_http_result()
    end
  end

  defp normalise_http_result({:ok, response}) do
    {:ok, Map.get(response, :status), Map.get(response, :body), Map.get(response, :headers, %{})}
  end

  defp normalise_http_result({:error, %{reason: {:tls_alert, alert}}}),
    do: {:error, "tls_error: #{tls_cause(alert)}"}

  defp normalise_http_result({:error, %{reason: reason}}), do: {:error, reason}
  defp normalise_http_result({:error, reason}), do: {:error, reason}

  # What the webhook's owner has to put right. The alert's name says it
  # (`certificate_expired`, `unknown_ca`), except for a certificate issued to
  # another host, which only the text of a general `handshake_failure` tells.
  defp tls_cause({name, detail}) when is_atom(name) do
    if inspect(detail) =~ "hostname_check_failed", do: "hostname_mismatch", else: name
  end

  defp tls_cause(_alert), do: "unknown"
end
