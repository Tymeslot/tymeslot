defmodule Tymeslot.AccountLimits.AccountStanding do
  @moduledoc """
  How far the platform trusts an account, for limits that should be tighter
  on an account nobody knows yet than on one with a history.

  `tier/1` answers one of:

  - `:new`: the account is younger than `config :tymeslot, :new_account_days`.
    Anyone can open one in a minute, so it gets the tightest limits. The
    default is 0 days, so no account is new: a self-hosted install's accounts
    are opened by the people who run it. A deployment that lets anyone sign
    up sets a number of days.
  - `:established`: the account is at least that old.
  - `:trusted`: something Core cannot see vouches for the account, such as a
    payment. Core's own rule never answers it.

  A deployment that knows more about its accounts plugs in a resolver with
  `config :tymeslot, :account_standing_resolver, MyResolver`: a module
  implementing this behaviour, which can defer to `by_age/1` for the
  accounts it has nothing to say about. Without one, `tier/1` is `by_age/1`.
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.Auth
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Clock

  @type tier :: :new | :established | :trusted

  @doc "The standing of `user`. A resolver must answer for any persisted user."
  @callback tier(UserSchema.t()) :: tier()

  @default_new_account_days 0

  @doc """
  The standing of `user`, a user or a user's id, from the configured
  resolver or, without one, from `by_age/1`. An id that names no user is
  `:new`, the tightest standing.
  """
  @spec tier(UserSchema.t() | pos_integer()) :: tier()
  def tier(%UserSchema{} = user) do
    case AppEnv.get_env(:tymeslot, :account_standing_resolver) do
      nil -> by_age(user)
      resolver -> resolver.tier(user)
    end
  end

  def tier(user_id) when is_integer(user_id) do
    case Auth.get_user(user_id) do
      {:ok, user} -> tier(user)
      {:error, :not_found} -> :new
    end
  end

  @doc """
  Core's rule: `:new` while the account is younger than
  `config :tymeslot, :new_account_days`, `:established` after.
  """
  @spec by_age(UserSchema.t()) :: :new | :established
  def by_age(%UserSchema{inserted_at: %DateTime{} = inserted_at}) do
    age_seconds = DateTime.diff(Clock.utc_now(), inserted_at, :second)
    if age_seconds >= new_account_days() * 86_400, do: :established, else: :new
  end

  def by_age(%UserSchema{inserted_at: nil}), do: :new

  defp new_account_days,
    do: AppEnv.get_env(:tymeslot, :new_account_days, @default_new_account_days)
end
