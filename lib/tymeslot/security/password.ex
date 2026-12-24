defmodule Tymeslot.Security.Password do
  @moduledoc """
  Password hashing and verification.

  New passwords are hashed with Argon2id. Accounts created before Argon2id
  still hold bcrypt hashes, which verify as well; `rehash/2` gives the
  replacement to store once such a password has been proved
  (`Tymeslot.Auth.PasswordUpgrade`).

  ## Cost

  Every hash takes 16 MiB and 4 passes in one lane, which is above OWASP's
  minimum of 12 MiB and 3 passes. Hashing runs on the dirty CPU schedulers, so
  a node holds at most 16 MiB per core for it, however many people sign in at
  once, and the memory goes back to the operating system after each hash.
  Measured on a server core: about 50 ms, against 240 ms for bcrypt.

  The costs can be overridden with `config :tymeslot, #{inspect(__MODULE__)},
  m_cost: ..., t_cost: ...`, `m_cost` being the power of two of KiB. Changing
  them needs no migration: `rehash/2` also replaces Argon2id hashes made at
  other costs.

  ## Timing

  A bcrypt check takes several times as long as an Argon2id one, so checking
  only the stored kind would tell an attacker which addresses hold an account
  with an old hash. Every verification, and the dummy one for an account that
  does not exist, therefore pays for both.
  """

  alias Tymeslot.AppEnv

  @default_costs [t_cost: 4, m_cost: 14]

  # Argon2's type number for Argon2id, as `argon2_elixir` takes it.
  @argon2id 2

  # bcrypt reads this much of a password and ignores the rest.
  @bcrypt_max_bytes 72

  @spec hash_password(String.t()) :: String.t()
  def hash_password(password) when is_binary(password) do
    # The library returns a tuple for `format: :report`, so the match is what
    # tells Dialyzer that these options always give a string.
    <<_hash::binary>> = Argon2.hash_pwd_salt(password, argon2_opts())
  end

  @spec verify_password(String.t(), String.t()) :: boolean()
  def verify_password(password, "$argon2" <> _rest = hash) when is_binary(password) do
    Bcrypt.no_user_verify()
    Argon2.verify_pass(password, hash)
  end

  def verify_password(password, hash) when is_binary(password) and is_binary(hash) do
    Argon2.no_user_verify(argon2_opts())
    Bcrypt.verify_pass(password, hash)
  end

  @doc """
  Simulates a password hash check to prevent timing attacks.

  Call this when a user lookup fails so that the response time is
  indistinguishable from a real password verification attempt.
  """
  @spec no_user_verify() :: false
  def no_user_verify do
    Bcrypt.no_user_verify()
    Argon2.no_user_verify(argon2_opts())
  end

  @doc """
  The hash to store in place of `hash`, now that `password` has been verified
  against it: `{:ok, new_hash}`, or `:current` when `hash` is already
  Argon2id at today's costs.

  A bcrypt hash is also `:current` when the password is longer than bcrypt
  reads. Only its first #{@bcrypt_max_bytes} bytes were proved, so hashing all
  of it could turn a slip in the unread part into the only password that works.
  """
  @spec rehash(String.t(), String.t()) :: {:ok, String.t()} | :current
  def rehash(password, "$2" <> _rest) when byte_size(password) > @bcrypt_max_bytes, do: :current

  def rehash(password, hash) when is_binary(password) and is_binary(hash) do
    if String.starts_with?(hash, current_prefix()),
      do: :current,
      else: {:ok, hash_password(password)}
  end

  defp argon2_opts do
    @default_costs
    |> Keyword.merge(AppEnv.get_env(:tymeslot, __MODULE__, []))
    |> Keyword.merge(parallelism: 1, argon2_type: @argon2id)
  end

  # How every hash made at today's costs begins.
  defp current_prefix do
    opts = argon2_opts()

    "$argon2id$v=19$m=#{Integer.pow(2, opts[:m_cost])},t=#{opts[:t_cost]},p=#{opts[:parallelism]}$"
  end
end
