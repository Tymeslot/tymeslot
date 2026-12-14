defmodule Tymeslot.Security.Captcha.Altcha do
  @moduledoc """
  ALTCHA proof-of-work: issues signed challenges and verifies the solutions
  visitors send back.

  Proof-of-work, signing and the solution check come from the `altcha`
  library (protocol V2); this module chooses the cost, owns the HMAC secret,
  rejects what the library accepts but we never issue, and adds the replay
  protection the library does not have.

  ## Replay protection

  A verified payload is single use: its signature is recorded through
  `Tymeslot.Security.Captcha.SpentChallengeQueries`, and a second submission of
  the same challenge is `{:error, :replayed}`. The key is the challenge's
  signature, which our own HMAC has validated, never the client's bytes.

  ## Expiry

  Every challenge we issue expires `expires_in_seconds/0` after issue, and the
  signature covers that value. The library treats a missing or zero expiry as
  "never expires", so `verify/1` refuses those, and any expiry further out than
  we would ever issue, before trusting the library's own check. Times here are
  read with `System.os_time/1`, the clock the library's expiry check uses, so
  the two cannot disagree.

  ## Unreachable

  When the widget cannot fetch a challenge (a refused `/altcha/challenge`
  under its rate limit, or the network failing), the `Altcha` hook posts
  `ALTCHA_CHALLENGE_UNREACHABLE` in place of a payload, so the visitor is
  told to try again rather than to check their browser: `verify/1` answers
  it `{:error, :unreachable}`.

  ## Insecure context

  The widget runs only in a secure context: a page served over HTTPS, or over
  plain HTTP from a loopback host. Anywhere else the hook posts
  `ALTCHA_INSECURE_CONTEXT`, and `verify/1` answers it
  `{:error, :insecure_context}`: no retry can pass, so the visitor is told
  the form cannot be verified on this connection. `secure_origin?/1` says
  whether a public URL gives its pages a secure context.
  """

  alias Altcha.V2
  alias Plug.Crypto.KeyGenerator
  alias Tymeslot.AppEnv
  alias Tymeslot.AppSettings
  alias Tymeslot.Security.Captcha.SpentChallengeQueries

  @algorithm "PBKDF2/SHA-256"
  @expires_in_seconds 600
  # Slack for clock differences between nodes before a far-future expiry is
  # treated as forged.
  @expiry_slack_seconds 60
  @max_payload_bytes 10_000
  # Posted by assets/js/hooks/altcha_hook.js when no challenge could be fetched,
  # and when the page is not a secure context, where the widget cannot run.
  @unreachable_marker "ALTCHA_CHALLENGE_UNREACHABLE"
  @insecure_context_marker "ALTCHA_INSECURE_CONTEXT"
  @secret_salt "tymeslot altcha challenge v1"
  # PBKDF2 iterations per attempt. A solve tries counters until a derived key
  # starts with one zero byte, 256 attempts on average, so the work grows with
  # the cost; solve time grows roughly with it, on top of the widget's 500 ms
  # minimum and a fixed overhead, and varies widely between solves.
  #
  # Chosen from browser timings on a budget-phone stand-in (Chromium, 6x CPU
  # throttling, four workers pinned to one core), median / p90 over pooled runs:
  # 2,000: 0.9 / 1.7 s (30 runs); 3,000: 1.6 / 2.3 s (20); 5,000: 1.4 / 3.4 s
  # (30); 15,000: 2.2 / 6.9 s (20). Low's 2,500 was not measured. The runs were
  # noisy (a shared, loaded machine). To measure again, price every difficulty
  # alike with the dev route's `cost` parameter (`TymeslotWeb.Dev.CaptchaController`)
  # and time the widget from its `verifying` to its `verified` state change.
  @default_costs %{"low" => 2_500, "standard" => 5_000, "high" => 15_000}

  @doc "Seconds a challenge stays valid after it is issued."
  @spec expires_in_seconds() :: pos_integer()
  def expires_in_seconds, do: @expires_in_seconds

  @doc """
  PBKDF2 iteration count for a difficulty preset (`"low"`, `"standard"` or
  `"high"`). Overridable through `config :tymeslot, #{inspect(__MODULE__)}, costs: %{...}`.
  Any other value, which only hand-edited data or a deployment's own config
  can produce, is priced as `"standard"` so the challenge endpoint keeps
  working.
  """
  @spec cost(String.t() | atom()) :: pos_integer()
  def cost(difficulty) when is_atom(difficulty),
    do: cost(Atom.to_string(difficulty))

  def cost(difficulty) do
    costs = AppEnv.get_env(:tymeslot, __MODULE__, [])[:costs] || @default_costs
    Map.get_lazy(costs, difficulty, fn -> Map.fetch!(costs, "standard") end)
  end

  @doc "Issues a signed challenge priced by the live difficulty setting."
  @spec create_challenge() :: V2.Challenge.t()
  def create_challenge do
    V2.create_challenge(%V2.CreateChallengeOptions{
      algorithm: @algorithm,
      cost: cost(AppSettings.get(:altcha_difficulty)),
      expires_at: System.os_time(:second) + @expires_in_seconds,
      hmac_signature_secret: hmac_secret()
    })
  end

  @doc """
  Whether `value` is something `verify/1` checks as a payload (and so spends
  when it verifies): not nothing, and not a marker the hook posts in place of
  one.
  """
  @spec payload?(term()) :: boolean()
  def payload?(value) when value in [nil, "", @unreachable_marker, @insecure_context_marker],
    do: false

  def payload?(value), do: is_binary(value)

  @doc """
  Verifies the base64 (or raw) JSON payload the widget submits and spends it.

  `:ok` means the payload carries a challenge we issued, unexpired, solved
  correctly, and not seen before.
  """
  @spec verify(String.t() | nil) ::
          :ok
          | {:error,
             :missing | :unreachable | :insecure_context | :invalid | :expired | :replayed}
  def verify(nil), do: {:error, :missing}
  def verify(""), do: {:error, :missing}
  def verify(@unreachable_marker), do: {:error, :unreachable}
  def verify(@insecure_context_marker), do: {:error, :insecure_context}
  def verify(payload) when not is_binary(payload), do: {:error, :invalid}
  def verify(payload) when byte_size(payload) > @max_payload_bytes, do: {:error, :invalid}

  def verify(payload) do
    with %V2.Payload{challenge: %V2.Challenge{} = challenge, solution: solution} = decoded <-
           V2.decode_payload(payload),
         :ok <- check_shape(challenge.parameters, solution),
         :ok <- check_solution(decoded) do
      SpentChallengeQueries.spend(
        challenge.signature,
        DateTime.from_unix!(challenge.parameters.expires_at)
      )
    else
      {:error, _reason} = error -> error
      _other -> {:error, :invalid}
    end
  end

  @doc """
  Whether browsers treat pages served from `url` as a secure context, which
  the widget needs: an `https` URL, or an `http` one whose host is loopback
  (`localhost`, a `*.localhost` name, `127.0.0.0/8` or `[::1]`).
  """
  @spec secure_origin?(String.t()) :: boolean()
  def secure_origin?(url) do
    case URI.parse(url) do
      %URI{scheme: "https"} -> true
      %URI{scheme: "http", host: host} when is_binary(host) -> loopback_host?(host)
      _other -> false
    end
  end

  defp loopback_host?(host) do
    host = String.downcase(host)

    host == "localhost" or String.ends_with?(host, ".localhost") or
      case :inet.parse_address(String.to_charlist(host)) do
        {:ok, {127, _b, _c, _d}} -> true
        {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
        _other -> false
      end
  end

  # The signature covers the parameters in canonical JSON, which follows
  # JavaScript's number rules: `10000.0` and `1e4` sign the same as `10000`.
  # A visitor can therefore submit a validly signed challenge whose numbers are
  # floats, and the library would hand them to `:crypto` and raise. So every
  # field the library feeds into crypto, or that decides expiry, is pinned to
  # exactly what we issue before the library sees it.
  defp check_shape(
         %V2.ChallengeParameters{
           algorithm: @algorithm,
           nonce: nonce,
           salt: salt,
           key_prefix: key_prefix,
           cost: cost,
           key_length: key_length,
           memory_cost: nil,
           parallelism: nil,
           data: nil,
           expires_at: expires_at
         },
         %V2.Solution{counter: counter, derived_key: derived_key}
       )
       when is_binary(nonce) and is_binary(salt) and is_binary(key_prefix) and
              is_integer(cost) and cost > 0 and is_integer(key_length) and key_length > 0 and
              is_integer(counter) and counter >= 0 and is_binary(derived_key) do
    check_expiry_shape(expires_at)
  end

  defp check_shape(_parameters, _solution), do: {:error, :invalid}

  # A challenge we issued always carries an integer expiry between now and
  # `@expires_in_seconds` ahead; the library reads a missing or zero one as
  # "never expires". A past expiry is left to the library, which reports it as
  # expired.
  defp check_expiry_shape(expires_at)
       when is_integer(expires_at) and expires_at != 0 do
    if expires_at <= System.os_time(:second) + @expires_in_seconds + @expiry_slack_seconds,
      do: :ok,
      else: {:error, :invalid}
  end

  defp check_expiry_shape(_expires_at), do: {:error, :invalid}

  defp check_solution(%V2.Payload{challenge: challenge, solution: solution}) do
    result =
      V2.verify_solution(%V2.VerifySolutionOptions{
        challenge: challenge,
        solution: solution,
        hmac_signature_secret: hmac_secret()
      })

    cond do
      result.expired -> {:error, :expired}
      result.verified -> :ok
      true -> {:error, :invalid}
    end
  end

  # The secret is derived from SECRET_KEY_BASE, so there is no extra variable
  # to set, and rotating the base only invalidates outstanding challenges. The
  # derivation is slow by design, so it is cached with the base it came from;
  # a different base recomputes. A missing base raises rather than caching a
  # key derived from nothing.
  defp hmac_secret do
    base = secret_key_base()

    case :persistent_term.get({__MODULE__, :hmac_secret}, nil) do
      {^base, secret} ->
        secret

      _stale_or_missing ->
        secret = KeyGenerator.generate(base, @secret_salt, length: 32)
        :persistent_term.put({__MODULE__, :hmac_secret}, {base, secret})
        secret
    end
  end

  defp secret_key_base do
    case AppEnv.get_env(:tymeslot, TymeslotWeb.Endpoint)[:secret_key_base] do
      base when is_binary(base) and byte_size(base) >= 32 ->
        base

      _missing ->
        raise ArgumentError, "ALTCHA needs the endpoint's secret_key_base (at least 32 bytes)"
    end
  end
end
