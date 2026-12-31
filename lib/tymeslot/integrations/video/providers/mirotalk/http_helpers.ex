defmodule Tymeslot.Integrations.Video.Providers.MiroTalk.HttpHelpers do
  @moduledoc false

  require Logger

  alias Tymeslot.Infrastructure.HTTPClient
  alias Tymeslot.Security.SsrfBlockedError
  alias Tymeslot.Security.SsrfGuard

  @doc """
  Sends a request over HTTPS, falling back to plain http on connection errors
  where the base URL is an `http://` one.

  `fun` receives the fully-built URL and must return
  `{:ok, %Req.Response{}}` or `{:error, reason}`.

  A base URL that is already `https://` is requested as it stands, once: there
  is no other scheme to fall back to.

  An `%SsrfBlockedError{}` is terminal: the fallback is skipped, because the
  host is blocked regardless of scheme.

  The fallback sends the API key in the clear, so it runs only where the
  operator has opted into private addresses for video. That switch is how a
  deployment declares its MiroTalk is on its own network; everywhere else an
  unreachable HTTPS endpoint is reported as the error it is, rather than being
  retried in a form that would leak the credential to anyone on the path.
  """
  @spec try_https_then_http(String.t(), String.t(), (String.t() ->
                                                       {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def try_https_then_http(base_url, path, fun) when is_binary(base_url) and is_binary(path) do
    https_url = force_https(base_url)

    case fun.(https_url <> path) do
      {:error, %SsrfBlockedError{}} = blocked ->
        blocked

      {:error, exception} when is_exception(exception) and https_url != base_url ->
        maybe_retry_in_the_clear(base_url, path, fun, exception)

      result ->
        result
    end
  end

  def try_https_then_http(base_url, path, fun) do
    fun.(base_url <> path)
  end

  defp maybe_retry_in_the_clear(base_url, path, fun, exception) do
    if SsrfGuard.allow_private_for_video?() do
      fun.(base_url <> path)
    else
      Logger.warning(
        "MiroTalk server did not answer over HTTPS and the cleartext retry is " <>
          "not available, because private addresses are not allowed for video",
        server: HTTPClient.log_safe_origin(base_url)
      )

      {:error, exception}
    end
  end

  @doc """
  Upgrades an `http://` URL to HTTPS; an `https://` one is returned as it is.

  Only the scheme changes, never the server the URL names. The API key travels
  with every request, and another port on the same host may be a different
  service's, so a port the URL names is kept. Port 80, named or implied, is
  plain http's own and becomes 443.
  """
  @spec force_https(String.t()) :: String.t()
  def force_https(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "http", port: port} = uri ->
        URI.to_string(%URI{uri | scheme: "https", port: https_port(port)})

      _already_https ->
        url
    end
  end

  defp https_port(80), do: 443
  defp https_port(port), do: port
end
