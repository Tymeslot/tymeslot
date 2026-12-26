defmodule Tymeslot.Integrations.Shared.OAuth.ErrorParser do
  @moduledoc """
  Shared OAuth error-message builder used by all provider OAuth helpers.

  Extracts the OAuth `error` field from token-endpoint HTTP error bodies and
  formats it as a human-readable reason string.  The status guard ensures that
  only **400** and **401** responses are inspected for an OAuth-protocol error
  code — these are the only statuses token endpoints use for protocol-level
  failures.  All other statuses (5xx server errors, unexpected 4xx codes, etc.)
  fall back to a generic message that does *not* match any permanent-auth
  marker in `ResponseHandler`, so transient infrastructure errors are never
  misclassified as permanent auth failures.
  """

  @oauth_error_statuses [400, 401]

  @doc """
  Whether `status` is one a token endpoint uses for an OAuth protocol-level
  failure, so the body should be read for an error code rather than the
  status treated as a transport problem. Google and Microsoft both answer
  `invalid_client` with a 401, not a 400 (Zoom answers it with a 400), so a
  client that only reads 400 bodies takes a refused app for an outage.
  """
  defguard is_oauth_error_status(status) when status in @oauth_error_statuses

  @doc """
  The OAuth error code a token endpoint's refusal carries, or `nil` for a
  status it does not use for one, or a body without one.
  """
  @spec error_code(integer(), term()) :: String.t() | nil
  def error_code(status, body) when is_oauth_error_status(status),
    do: parse_oauth_error_type(body)

  def error_code(_status, _body), do: nil

  @doc """
  Whether `message` is one `build_message/3` built from an OAuth error code,
  so the provider answered the request and refused it, as opposed to a
  message that only gives a status or describes a request that got no answer.

  ## Examples

      iex> ErrorParser.names_error_code?("Token refresh failed: invalid_scope")
      true

      iex> ErrorParser.names_error_code?("Token refresh failed: HTTP 503 (see logs for details)")
      false
  """
  @spec names_error_code?(term()) :: boolean()
  def names_error_code?(message) when is_binary(message),
    do: message =~ ~r/\A[\w ]+ failed: (?!HTTP \d{3} \(see logs)./

  def names_error_code?(_message), do: false

  @doc """
  Builds a human-readable error message from an HTTP error response.

  For 400/401 responses whose body contains a JSON `{"error": "..."}` field,
  the OAuth error code is embedded directly in the message so that
  `BreakerOutcome` can tell a grant its owner has to renew (`invalid_grant`)
  from an app the operator has to fix (`invalid_client`).

  For all other statuses, or when the body does not contain an OAuth error
  code, a generic message is returned that will *not* trigger the
  permanent-auth fast-path.

  ## Examples

      iex> ErrorParser.build_message("Token refresh failed", 400, ~s({"error":"invalid_grant"}))
      "Token refresh failed: invalid_grant"

      iex> ErrorParser.build_message("Token refresh failed", 503, ~s({"error":"access_denied"}))
      "Token refresh failed: HTTP 503 (see logs for details)"

      iex> ErrorParser.build_message("Token refresh failed", 400, "Bad Request")
      "Token refresh failed: HTTP 400 (see logs for details)"
  """
  @spec build_message(String.t(), integer(), term()) :: String.t()
  def build_message(prefix, status, body) do
    case error_code(status, body) do
      nil -> "#{prefix}: HTTP #{status} (see logs for details)"
      error_code -> "#{prefix}: #{error_code}"
    end
  end

  # Returns the value of the `"error"` key from a JSON body, or nil.
  # Non-binary bodies and non-JSON binaries both return nil — defensive
  # against unexpected response shapes without raising.
  @spec parse_oauth_error_type(term()) :: String.t() | nil
  defp parse_oauth_error_type(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"error" => error}} when is_binary(error) -> error
      _other -> nil
    end
  end

  defp parse_oauth_error_type(_body), do: nil
end
