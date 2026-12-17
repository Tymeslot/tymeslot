defmodule Tymeslot.Test.AltchaHelpers do
  @moduledoc """
  Builds the payloads the ALTCHA widget would submit, solved for real at the
  test cost (see `config/test.exs`), and deliberately broken variants.
  """

  alias Altcha.V2
  alias Plug.Crypto.KeyGenerator
  alias Tymeslot.Captcha.Altcha

  @doc "A freshly issued challenge, solved, as the widget's base64 JSON payload."
  @spec solved_payload() :: String.t()
  def solved_payload, do: encode(Altcha.create_challenge())

  @doc """
  A solved payload for a challenge signed with the real secret but built
  differently from what we issue.

  Options:

    * `:expires_at`: the expiry to sign (unix seconds, or `nil` for none)
    * `:tamper_signature`: when `true`, flips the signature after solving
    * `:tamper_solution`: when `true`, replaces the derived key with zeros
    * `:memory_cost`: the memory cost (KiB) to sign and solve at, in place of
      the one the server issues
    * `:parallelism`: the lanes to sign and solve with, in place of one
  """
  @spec payload_with(keyword()) :: String.t()
  def payload_with(opts) do
    expires_at = Keyword.get(opts, :expires_at, System.os_time(:second) + 600)

    challenge =
      V2.create_challenge(%V2.CreateChallengeOptions{
        algorithm: "ARGON2ID",
        cost: 1,
        key_prefix: "0",
        expires_at: expires_at,
        memory_cost: Keyword.get(opts, :memory_cost, Altcha.memory_cost()),
        parallelism: Keyword.get(opts, :parallelism, 1),
        derive_key_fn: &Altcha.derive_key/3,
        hmac_signature_secret: secret()
      })

    challenge =
      if Keyword.get(opts, :tamper_signature, false),
        do: %{challenge | signature: String.duplicate("0", 64)},
        else: challenge

    encode(challenge, tamper_solution: Keyword.get(opts, :tamper_solution, false))
  end

  @doc """
  Decodes a solved payload to its JSON map, applies `fun`, and re-encodes it,
  for payloads that are well-formed JSON but carry odd values.
  """
  @spec rewrite(String.t(), (map() -> map())) :: String.t()
  def rewrite(payload, fun) do
    payload |> Base.decode64!() |> Jason.decode!() |> fun.() |> Jason.encode!() |> Base.encode64()
  end

  defp encode(challenge, opts \\ []) do
    solution =
      V2.solve_challenge(%V2.SolveChallengeOptions{
        challenge: challenge,
        derive_key_fn: &Altcha.derive_key/3
      })

    solution =
      if opts[:tamper_solution],
        do: %{solution | derived_key: String.duplicate("0", 64)},
        else: solution

    %V2.Payload{challenge: challenge, solution: solution}
    |> Jason.encode!()
    |> Base.encode64()
  end

  defp secret do
    base = Application.fetch_env!(:tymeslot, TymeslotWeb.Endpoint)[:secret_key_base]
    KeyGenerator.generate(base, "tymeslot altcha challenge v1", length: 32)
  end
end
