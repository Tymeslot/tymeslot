defmodule Tymeslot.Infrastructure.BreakerOutcome do
  @moduledoc """
  Decides what a call's result says about the *provider's* health.

  A circuit breaker exists to stop hammering a service that is down. That makes
  the only question it needs answered "is the remote side unwell?", which is a
  narrower question than "did this call fail?". A rejected OAuth grant, a
  missing scope, a 404, a changeset error: all of these are failures, and none
  of them is evidence that the provider is unavailable. Counting them as
  outages opens a breaker that is shared by every tenant, so one user's bad
  credentials stop everyone else's calls.

  Hence three outcomes rather than two:

  - `:failure` - the provider looks unwell (transport errors, 5xx, 408, 429, and
    anything a caller explicitly tags `{:provider_error, reason}`).
  - `:success` - the call worked.
  - `:ignore` - the call failed, but for a reason local to us or specific to
    this tenant's data. Breaker state is left completely untouched: it neither
    trips nor counts towards closing a half-open breaker.

  The `{:provider_error, reason}` tag is the deliberate escape hatch, and the
  video providers already use it: `ZoomProvider.classify_token_result/1` hands
  back a plain `{:error, _}` for a rejected grant and `{:provider_error, _}`
  for "anything else, for the breaker to witness". This module is where that
  convention is decided once, so a new provider inherits it instead of growing
  another copy.
  """

  @type outcome :: :success | :failure | :ignore

  # What an OAuth token endpoint's error code says, by who can put it right.
  #
  # The grant: expired, revoked, or waiting for its owner to sign in or
  # consent again. Only the owner reconnecting fixes it. `unauthorized_client`
  # is one too, although it names the client: Google answers it for a token
  # issued to another client id than the one configured now, and Microsoft for an
  # app the account's own organisation does not have (AADSTS700016). Neither says
  # anything about the provider's other accounts.
  @oauth_grant_codes ~w(invalid_grant interaction_required consent_required access_denied
                        unauthorized_client)

  # The deployment's own app registration: its client secret is wrong or has
  # expired, or the app was deleted or disabled.
  # Every account of the provider is refused alike until the operator fixes
  # it, and all of them work again once they have; reconnecting is refused the
  # same way. `oauth_client_rejected` is the reason atom callers carry this
  # as, listed so a message that embeds the atom is recognised too.
  @oauth_client_codes ~w(invalid_client deleted_client disabled_client oauth_client_rejected)

  # The provider's own trouble, sent as an OAuth error rather than a 5xx.
  @oauth_outage_codes ~w(temporarily_unavailable server_error)

  # A bare atom reason (`:unauthorized`, `:invalid_credentials`,
  # `:token_expired`) must be recognised as a rejected credential too, or it
  # would fall through to `{:provider_error, _}` and trip the shared breaker.
  @permanent_credential_error_atoms [:unauthorized, :invalid_credentials, :token_expired]

  # String markers are matched against whole-word tokens extracted from the
  # lowercased error reason (split on non-alphanumeric/underscore
  # boundaries), which prevents `"invalid_grant"` from matching extended
  # forms such as `"invalid_grant_period_started"` and prevents
  # `"unauthorized"` false positives from strings like `"unauthorized
  # origin"` produced by CalDAV servers and Google JS-API errors — which is
  # also why the string list omits `"unauthorized"`: the atom form already
  # covers it without that risk.
  defp names_code?(reason, codes), do: Enum.any?(error_tokens(reason), &(&1 in codes))

  @doc """
  Whether `reason` describes a permanently rejected credential (an expired or
  revoked OAuth grant, one its owner has to consent to again, a refused API
  key) rather than a provider outage.

  A caller that gets `true` back should surface this as a plain `{:error, _}`
  that bypasses the breaker entirely; the tenant needs to reconnect, and
  retrying or counting it against a shared breaker helps no one.
  """
  @spec permanent_credential_error?(term()) :: boolean()
  def permanent_credential_error?(reason) when is_atom(reason),
    do: reason in @permanent_credential_error_atoms

  def permanent_credential_error?(reason) when is_binary(reason),
    do: names_code?(reason, @oauth_grant_codes)

  def permanent_credential_error?({:exception, message}) when is_binary(message),
    do: permanent_credential_error?(message)

  # MiroTalk's and Whereby's connection tests: the server refused the key.
  def permanent_credential_error?({:invalid_api_key, _message}), do: true

  def permanent_credential_error?(_reason), do: false

  @doc """
  Whether `reason` says the provider refused this deployment's own OAuth app
  (a wrong or expired client secret, a deleted or disabled app) rather than
  the account being used.

  The operator's to fix, never the owner's: a caller that gets `true` back
  must not ask the owner to reconnect, nor count the failure against their
  integration or the provider's breaker, and may retry, since everything works
  again once the app is fixed. `:oauth_client_rejected` is the reason atom to
  carry it as. `Tymeslot.Integrations.Shared.OAuth.ClientRefusal` has already
  told the operator by the time a caller sees it.
  """
  @spec client_rejected?(term()) :: boolean()
  def client_rejected?(:oauth_client_rejected), do: true

  def client_rejected?(reason) when is_binary(reason),
    do: names_code?(reason, @oauth_client_codes)

  def client_rejected?({:exception, message}) when is_binary(message),
    do: client_rejected?(message)

  def client_rejected?(_reason), do: false

  @doc """
  Whether `message` carries an OAuth error code by which a provider reports
  its own outage (`temporarily_unavailable`, `server_error`).
  """
  @spec oauth_outage?(String.t()) :: boolean()
  def oauth_outage?(message) when is_binary(message),
    do: names_code?(message, @oauth_outage_codes)

  @doc """
  Splits an error reason into whole-word, lowercased tokens for marker
  matching (used by `permanent_credential_error?/1` and
  `client_rejected?/1`). Exposed so other modules doing the same kind of
  matching (e.g. `HealthCheck.ResponseHandler`) can share this rather than
  carrying their own copy. Non-UTF-8 reasons (some providers hand back raw
  bytes) tokenise to nothing rather than blowing up `String.downcase/1`.
  """
  @spec error_tokens(term()) :: [String.t()]
  def error_tokens(reason) do
    if String.valid?(reason) do
      reason |> String.downcase() |> String.split(~r/[^a-z0-9_]+/, trim: true)
    else
      []
    end
  end

  # Reasons that describe the connection itself rather than the response, plus
  # the structured "provider cannot serve this right now" reasons a client can
  # report directly instead of a raw HTTP status (rate limiting, an explicit
  # outage signal).
  #
  # `server_error` belongs here for the same reason `classify_status/1` treats
  # a 5xx as a failure: it is the name the calendar clients
  # (`CalDAV.Http`, `Exchange.Client`) give a 5xx once they have classified it,
  # so a status that would trip the breaker as `{:http_error, 500}` has to trip
  # it in atom form too. Without it every calendar 5xx was scored `:ignore` and
  # a server answering nothing but 500s could never open its breaker.
  #
  # `malformed_response` is the JSON API clients' name, calendar and video
  # alike, for a reply whose body will not decode (`Shared.ApiResponse`),
  # typically a proxy or load balancer answering with HTML in front of a
  # struggling provider. A provider that answers nothing but garbage still has
  # to be able to open its breaker.
  @transport_reasons ~w(
    timeout network_error closed econnrefused econnreset ehostunreach
    enetunreach etimedout nxdomain closed_by_peer socket_closed_remotely
    rate_limited service_unavailable server_error malformed_response
  )a

  @transport_tokens Enum.map(@transport_reasons, &Atom.to_string/1)

  # Transport-level exception structs, matched by name so that neither Req nor
  # Mint has to be a compile-time dependency of this module.
  # `Infrastructure.HTTPClient` returns Req's: it converts Mint's and Finch's.
  @transport_exceptions ~w(
    Elixir.Req.TransportError Elixir.Req.HTTPError
    Elixir.Mint.TransportError Elixir.Mint.HTTPError
  )a

  # Why the HTTP client refused to put a request on the wire at all.
  @unsendable_reasons ~w(invalid_request_target invalid_header_name invalid_header_value)a

  @doc """
  Classifies a (normalised) call result.

  Anything unrecognised is treated as `:ignore` rather than `:failure`: an
  unclassified error is not evidence of an outage, and the cost of guessing
  wrong in that direction is a breaker that stays closed one call too long,
  against a breaker that opens for everyone on a local validation error.
  """
  @spec classify(term()) :: outcome()
  def classify(:ok), do: :success
  def classify({:ok, _result}), do: :success
  def classify({:provider_error, _reason}), do: :failure
  # The calendar clients report errors as `{:error, reason, message}`; the
  # message carries no classification signal, only the reason does.
  def classify({:error, reason, _message}), do: classify_error(reason)
  def classify({:error, reason}), do: classify_error(reason)
  # `execute_function/2` normalises bare values into `{:ok, _}`, so anything
  # still untagged here came from a caller reporting its own result.
  def classify(_other), do: :success

  # Google's codes for a limit on this deployment's whole project rather than
  # on one of its users, lowercased as `error_tokens/1` returns them.
  # https://developers.google.com/workspace/drive/api/guides/handle-errors
  # https://developers.google.com/webmaster-tools/v1/errors
  @app_limit_codes ~w(dailylimitexceeded dailylimitexceededunreg servinglimitexceeded)

  @doc """
  `classify/1` for a provider whose rate limits are each account's own. A rate
  limit answers `:ignore`: one account reaching its limit says nothing about
  the provider's health, and counting it would let that account open the
  breaker every other account shares.

  A limit whose message names a code for the whole app
  (`dailyLimitExceeded`) stops every account alike, so it still counts.
  """
  @spec classify_per_account_limits(term()) :: outcome()
  def classify_per_account_limits(result) do
    if rate_limit?(result) and not app_limit?(result), do: :ignore, else: classify(result)
  end

  defp app_limit?({:error, _reason, message}) when is_binary(message),
    do: names_code?(message, @app_limit_codes)

  defp app_limit?(_result), do: false

  defp rate_limit?({:provider_error, reason}), do: rate_limit_reason?(reason)
  defp rate_limit?({:error, reason, _message}), do: rate_limit_reason?(reason)
  defp rate_limit?({:error, reason}), do: rate_limit_reason?(reason)
  defp rate_limit?(_result), do: false

  defp rate_limit_reason?(:rate_limited), do: true
  defp rate_limit_reason?({:rate_limited, _retry_after}), do: true
  defp rate_limit_reason?({:http_error, 429, _body}), do: true
  defp rate_limit_reason?({:http_error, 429}), do: true
  defp rate_limit_reason?(_reason), do: false

  @doc """
  Whether an error `reason` says the provider cannot serve the call right
  now (a transport failure, a timeout, 408, 429 or 5xx), so the same call may
  succeed if retried: exactly the reasons a breaker counts as a failure.

  The default retry rule of `Tymeslot.Infrastructure.Retry`, so a retry loop
  and the breaker around it agree on what is transient. A refusal from an open
  breaker is not: retrying it only asks the breaker again. A rate limit that
  names its wait (`{:rate_limited, seconds}`, as the Zoom and Teams profile
  requests report one) is transient too.
  """
  @spec transient?(term()) :: boolean()
  def transient?({:rate_limited, _retry_after}), do: true
  def transient?(reason), do: classify_error(reason) == :failure

  @doc """
  A short description of why a call counted as a `:failure`, safe to put in
  an admin alert or a log line.

  Only the classifying part of the result is kept: a reason atom, an HTTP
  status, an exception's module. Response bodies, exception messages and free
  text are dropped, because a provider call runs with decrypted credentials
  in scope and any of them can echo one back.

  The one thing taken from a message is a known transport reason. The JSON
  calendar clients fold every transport failure into `:network_error` and
  keep the underlying reason only in the message
  (`"Network error: %Req.TransportError{reason: :nxdomain}"`), and a DNS
  failure, a refused connection and a timeout call for different responses.
  Only a word from `@transport_reasons` is ever copied, never the text
  around it.
  """
  @spec failure_summary(term()) :: String.t()
  def failure_summary({:provider_error, reason}), do: "provider error: #{summarise(reason)}"

  def failure_summary({:error, reason, message}) when is_atom(reason) and is_binary(message) do
    case message_transport_reason(reason, message) do
      nil -> summarise(reason)
      detail -> "#{summarise(reason)} (#{detail})"
    end
  end

  def failure_summary({:error, reason, _message}), do: summarise(reason)
  def failure_summary({:error, reason}), do: summarise(reason)
  def failure_summary(_result), do: "unclassified"

  defp summarise({:unconfirmed, reason}), do: summarise(reason)
  defp summarise({:http_error, status, _body}), do: summarise({:http_error, status})
  defp summarise({:http_error, status}) when is_integer(status), do: "HTTP #{status}"
  defp summarise(nil), do: "unclassified"
  defp summarise(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp summarise(%module{reason: nil}), do: inspect(module)

  defp summarise(%module{reason: reason}) when is_atom(reason),
    do: "#{inspect(module)} (#{reason})"

  defp summarise(%module{}), do: inspect(module)
  defp summarise(_reason), do: "unclassified"

  defp message_transport_reason(reason, message) do
    own = Atom.to_string(reason)
    Enum.find(error_tokens(message), &(&1 in @transport_tokens and &1 != own))
  end

  # A breaker refusal from a nested call says nothing new about the provider,
  # and counting it would let an open breaker keep itself open.
  defp classify_error(:circuit_open), do: :ignore

  # A write that may have been made, judged by what lost its answer.
  defp classify_error({:unconfirmed, reason}), do: classify_error(reason)

  defp classify_error({:http_error, status, _body}), do: classify_status(status)
  defp classify_error({:http_error, status}), do: classify_status(status)

  defp classify_error(reason) when reason in @transport_reasons, do: :failure

  # Nothing was sent: the request itself is malformed (an API key with a line
  # break in it, say), which is this tenant's data rather than an outage.
  defp classify_error(%module{reason: reason})
       when module in @transport_exceptions and is_tuple(reason) and
              elem(reason, 0) in @unsendable_reasons,
       do: :ignore

  defp classify_error(%module{}) when module in @transport_exceptions, do: :failure

  # Everything else is ours or the tenant's: changeset errors, missing scopes,
  # rejected grants, not-found, misconfiguration.
  defp classify_error(_reason), do: :ignore

  # 429 and 5xx mean "the provider cannot serve this right now". 408 is a
  # timeout the provider reported about itself. Every other 4xx is a statement
  # about the request, not about the provider's health.
  defp classify_status(status) when is_integer(status) and status >= 500, do: :failure
  defp classify_status(429), do: :failure
  defp classify_status(408), do: :failure
  defp classify_status(status) when is_integer(status), do: :ignore
  defp classify_status(_status), do: :ignore
end
