defmodule Tymeslot.Captcha.Altcha do
  @moduledoc """
  ALTCHA proof-of-work: issues signed challenges and verifies the solutions
  visitors send back.

  Proof-of-work, signing and the solution check come from the `altcha`
  library (protocol V2); this module chooses the cost, supplies the key
  derivation, owns the HMAC secret, rejects what the library accepts but we
  never issue, and adds the replay protection the library does not have.

  ## Memory-hard proof of work

  Challenges are Argon2id (`derive_key/3`), so every attempt at one costs
  the solver `memory_cost/0` of memory as well as time: a solver on GPUs
  or many cores gains far less over a visitor's phone than it would against a
  CPU-only function. The library ships no Argon2id, so the derivation comes
  from `argon2_elixir`, a NIF on the dirty CPU schedulers.

  ## Capacity

  Verifying re-derives the key from the submitted counter, one derivation at
  `memory_cost/0`. A challenge buys at most one, whether or not it was solved
  (see *Replay protection*). Callers rate-limit before calling `verify/1`; on
  top of that, at most `max_concurrent_verifications/0` run at once on a node,
  each in a task under a bounded supervisor, so a flood spread over many
  addresses cannot exhaust memory. A payload arriving while every slot is taken
  is `{:error, :busy}` and is left unspent.

  ## Replay protection

  A challenge is single use, whether its solution is right or wrong: its
  signature is recorded through `Tymeslot.Captcha.SpentChallengeQueries` before
  the key is derived, and a second submission of the same challenge is
  `{:error, :replayed}`. Were a wrong solution to leave the challenge unspent,
  one unsolved challenge would buy derivations on the server until it expired.

  The order in `verify/1` is what makes this safe. The signature is checked
  before the challenge is spent, so invented signatures never reach the table,
  and the key is the challenge's signature, which our own HMAC has validated,
  never the client's bytes. The slot is taken before the challenge is spent, so
  a visitor told the server is busy keeps the challenge they solved.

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
  alias Plug.Crypto
  alias Plug.Crypto.KeyGenerator
  alias Tymeslot.AppEnv
  alias Tymeslot.AppSettings
  alias Tymeslot.Captcha.Altcha.Verifications
  alias Tymeslot.Captcha.SpentChallengeQueries
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Security.SecretKeyBase

  @algorithm "ARGON2ID"
  # Argon2's type number for Argon2id, as `argon2_elixir` takes it.
  @argon2id 2
  # One lane per derivation: the widget already runs one worker per core, so
  # more lanes would only let a solver spread each attempt over more cores.
  @parallelism 1
  # A solve tries counters until a derived key starts with this hex digit,
  # sixteen attempts on average. Few attempts, each costly in memory, is what
  # makes the work memory-hard; the time cost per attempt sets the difficulty.
  @key_prefix "0"
  # KiB per derivation; Argon2 takes powers of two from 8 KiB.
  @min_memory_cost 8
  @default_memory_cost 8_192
  @default_max_concurrent_verifications 12
  @verification_timeout_ms 5_000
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
  # Argon2id passes over memory per attempt (its time cost). A solve averages
  # sixteen attempts but varies widely, on top of the widget's 500 ms minimum.
  #
  # Chosen, with the memory cost, from browser timings on a budget-phone
  # stand-in (Chromium, 6x CPU throttling, four workers pinned to one core),
  # median / p90 over 12 runs at 8 MiB: 1 pass: 1.0 / 1.4 s; 2: 1.1 / 4.0 s;
  # 3: 2.5 / 7.6 s. At one pass, 16 MiB took 1.7 to 2.2 s, 32 MiB 3.1 s and
  # 64 MiB 5.7 s, too slow for the lowest preset. The runs were noisy (a
  # shared, loaded machine). To measure again, set the costs with the dev
  # route's `cost` and `memory` parameters (`TymeslotWeb.Dev.CaptchaController`)
  # and time the widget from its `verifying` to its `verified` state change.
  @default_costs %{"low" => 1, "standard" => 2, "high" => 3}

  @doc "Seconds a challenge stays valid after it is issued."
  @spec expires_in_seconds() :: pos_integer()
  def expires_in_seconds, do: @expires_in_seconds

  @doc """
  Argon2id time cost (passes over memory per attempt) for a difficulty preset (`"low"`, `"standard"` or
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

  @doc """
  KiB of memory each Argon2id derivation takes, on the visitor's device per
  attempt and on the server per verification. Overridable through
  `config :tymeslot, #{inspect(__MODULE__)}, memory_cost: ...`, which must be a
  power of two of at least #{@min_memory_cost}; anything else raises, here and
  when `Tymeslot.Captcha.Altcha.Verifications` starts at boot.
  """
  @spec memory_cost() :: pos_integer()
  def memory_cost do
    case AppEnv.get_env(:tymeslot, __MODULE__, [])[:memory_cost] || @default_memory_cost do
      kib when is_integer(kib) and kib >= @min_memory_cost and Bitwise.band(kib, kib - 1) == 0 ->
        kib

      other ->
        raise ArgumentError,
              "ALTCHA memory_cost must be a power of two of at least #{@min_memory_cost} KiB, " <>
                "got: #{inspect(other)}"
    end
  end

  @doc """
  How many verifications may derive at once on this node, the size of the
  supervisor `Tymeslot.Captcha.Altcha.Verifications` starts. Overridable through
  `config :tymeslot, #{inspect(__MODULE__)}, max_concurrent_verifications: ...`,
  which must be a positive integer; anything else raises. Read once, at boot.
  """
  @spec max_concurrent_verifications() :: pos_integer()
  def max_concurrent_verifications do
    case AppEnv.get_env(:tymeslot, __MODULE__, [])[:max_concurrent_verifications] ||
           @default_max_concurrent_verifications do
      slots when is_integer(slots) and slots > 0 ->
        slots

      other ->
        raise ArgumentError,
              "ALTCHA max_concurrent_verifications must be a positive integer, " <>
                "got: #{inspect(other)}"
    end
  end

  @doc "The name of the supervisor verifications derive under."
  @spec verification_supervisor() :: atom()
  def verification_supervisor, do: Verifications

  @doc "Issues a signed challenge priced by the live difficulty setting."
  @spec create_challenge() :: V2.Challenge.t()
  def create_challenge do
    V2.create_challenge(%V2.CreateChallengeOptions{
      algorithm: @algorithm,
      cost: cost(AppSettings.get(:altcha_difficulty)),
      memory_cost: memory_cost(),
      parallelism: @parallelism,
      key_prefix: @key_prefix,
      derive_key_fn: &derive_key/3,
      expires_at: System.os_time(:second) + @expires_in_seconds,
      hmac_signature_secret: hmac_secret()
    })
  end

  @doc """
  Derives the key for one attempt at a challenge: Argon2id over the password
  (the nonce and the counter) and salt the library passes, at the challenge's
  time cost, memory cost and lanes. The library calls it to verify; anything
  that solves a challenge outside a browser (tests, tooling) passes it as the
  library's `derive_key_fn`.
  """
  @spec derive_key(V2.ChallengeParameters.t(), binary(), binary()) :: binary()
  def derive_key(
        %V2.ChallengeParameters{
          cost: cost,
          memory_cost: memory_cost,
          parallelism: parallelism,
          key_length: key_length
        },
        salt,
        password
      ) do
    password
    |> Argon2.Base.hash_password(salt,
      t_cost: cost,
      m_cost: log2(memory_cost),
      parallelism: parallelism,
      hashlen: key_length,
      argon2_type: @argon2id,
      format: :raw_hash
    )
    |> Base.decode16!(case: :lower)
  end

  # argon2_elixir takes the memory cost as a power of two.
  defp log2(power_of_two), do: power_of_two |> Integer.digits(2) |> length() |> Kernel.-(1)

  @doc """
  Whether `value` is something `verify/1` checks as a payload, which spends the
  challenge it carries even when the solution is wrong: not nothing, and not a
  marker the hook posts in place of one.
  """
  @spec payload?(term()) :: boolean()
  def payload?(value) when value in [nil, "", @unreachable_marker, @insecure_context_marker],
    do: false

  def payload?(value), do: is_binary(value)

  @doc """
  Verifies the base64 (or raw) JSON payload the widget submits and spends its
  challenge.

  `:ok` means the payload carries a challenge we issued, unexpired, solved
  correctly, and not seen before. `{:error, :busy}` means every verification
  slot was taken (see *Capacity*) and the challenge was left unspent, or that a
  verification that got a slot did not finish in time.
  """
  @spec verify(String.t() | nil) ::
          :ok
          | {:error,
             :missing
             | :unreachable
             | :insecure_context
             | :invalid
             | :expired
             | :replayed
             | :busy}
  def verify(nil), do: {:error, :missing}
  def verify(""), do: {:error, :missing}
  def verify(@unreachable_marker), do: {:error, :unreachable}
  def verify(@insecure_context_marker), do: {:error, :insecure_context}
  def verify(payload) when not is_binary(payload), do: {:error, :invalid}
  def verify(payload) when byte_size(payload) > @max_payload_bytes, do: {:error, :invalid}

  def verify(payload) do
    with %V2.Payload{challenge: %V2.Challenge{} = challenge, solution: solution} = decoded <-
           V2.decode_payload(payload),
         :ok <- check_shape(challenge.parameters, solution) do
      secret = hmac_secret()
      in_verification_slot(fn -> spend_and_check(decoded, secret) end)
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
  # exactly what we issue before the library sees it. The memory cost and
  # lanes are the ones we issue now, never a visitor's choice: a challenge
  # signed under another memory cost is refused rather than derived at it. A
  # claimed key without the prefix solves nothing, which the library would only
  # notice after deriving.
  defp check_shape(
         %V2.ChallengeParameters{
           algorithm: @algorithm,
           nonce: nonce,
           salt: salt,
           key_prefix: @key_prefix,
           cost: cost,
           key_length: key_length,
           memory_cost: memory_cost,
           parallelism: @parallelism,
           data: nil,
           expires_at: expires_at
         },
         %V2.Solution{counter: counter, derived_key: @key_prefix <> _rest}
       )
       when is_binary(nonce) and is_binary(salt) and is_integer(cost) and cost > 0 and
              is_integer(key_length) and key_length > 0 and is_integer(counter) and
              counter >= 0 do
    if memory_cost === memory_cost(),
      do: check_expiry_shape(expires_at),
      else: {:error, :invalid}
  end

  defp check_shape(_parameters, _solution), do: {:error, :invalid}

  # A challenge we issued always carries an integer expiry between now and
  # `@expires_in_seconds` ahead; the library reads a missing or zero one as
  # "never expires". A past expiry is left to `check_expiry/1`, which reports it
  # as expired.
  defp check_expiry_shape(expires_at)
       when is_integer(expires_at) and expires_at != 0 do
    if expires_at <= System.os_time(:second) + @expires_in_seconds + @expiry_slack_seconds,
      do: :ok,
      else: {:error, :invalid}
  end

  defp check_expiry_shape(_expires_at), do: {:error, :invalid}

  # Runs `fun` in a task under the bounded verification supervisor and waits
  # for its answer. The supervisor counts its own children, so a slot is freed
  # when the task ends even if the caller has died meanwhile. The reply comes
  # to an alias, which is dropped on timeout, so a late answer never lands in
  # the caller's mailbox.
  defp in_verification_slot(fun) do
    reply_to = :erlang.alias([:reply])

    case Tasks.start_child(Verifications, fn -> send(reply_to, {reply_to, fun.()}) end) do
      {:ok, pid} ->
        monitor = Process.monitor(pid)
        await_verification(reply_to, monitor)

      {:error, :max_children} ->
        :erlang.unalias(reply_to)
        {:error, :busy}
    end
  end

  defp await_verification(reply_to, monitor) do
    receive do
      {^reply_to, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, _pid, _reason} ->
        :erlang.unalias(reply_to)
        {:error, :invalid}
    after
      @verification_timeout_ms ->
        :erlang.unalias(reply_to)
        Process.demonitor(monitor, [:flush])

        receive do
          {^reply_to, result} -> result
        after
          0 -> {:error, :busy}
        end
    end
  end

  # See *Replay protection* for why the steps come in this order.
  defp spend_and_check(%V2.Payload{challenge: challenge} = payload, secret) do
    with :ok <- check_expiry(challenge.parameters),
         :ok <- check_signature(challenge, secret),
         :ok <-
           SpentChallengeQueries.spend(
             challenge.signature,
             DateTime.from_unix!(challenge.parameters.expires_at)
           ) do
      check_solution(payload, secret)
    end
  end

  defp check_expiry(%V2.ChallengeParameters{expires_at: expires_at}) do
    if expires_at * 1000 < System.os_time(:millisecond), do: {:error, :expired}, else: :ok
  end

  # The library checks the signature too, but only in the call that also
  # derives the key.
  defp check_signature(%V2.Challenge{parameters: parameters, signature: signature}, secret)
       when is_binary(signature) do
    expected =
      :hmac
      |> :crypto.mac(:sha256, secret, V2.canonical_json(parameters))
      |> Base.encode16(case: :lower)

    if Crypto.secure_compare(signature, expected), do: :ok, else: {:error, :invalid}
  end

  defp check_signature(_challenge, _secret), do: {:error, :invalid}

  defp check_solution(%V2.Payload{challenge: challenge, solution: solution}, secret) do
    result =
      V2.verify_solution(%V2.VerifySolutionOptions{
        challenge: challenge,
        solution: solution,
        derive_key_fn: &derive_key/3,
        hmac_signature_secret: secret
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
    case SecretKeyBase.get() do
      base when is_binary(base) and byte_size(base) >= 32 ->
        base

      _missing ->
        raise ArgumentError, "ALTCHA needs the endpoint's secret_key_base (at least 32 bytes)"
    end
  end
end
