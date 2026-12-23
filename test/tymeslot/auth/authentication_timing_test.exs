defmodule Tymeslot.Auth.AuthenticationTimingTest do
  @moduledoc false

  # async: false is required: this raises the bcrypt cost factor, and that
  # config key is global to the VM, so a concurrent test would pay for it too.
  use Tymeslot.DataCase, async: false

  @moduletag :auth
  @moduletag :security
  @moduletag sync: :app_env

  alias Tymeslot.Auth.Authentication
  alias Tymeslot.Security.Password

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  # config/test.exs pins both hashes to a millisecond or so to keep the suite
  # quick, which leaves them the same order of magnitude as scheduler noise on
  # a contended CI runner. Measured at that cost, a healthy build and one with
  # a dummy hash deleted produce overlapping ratios, so no threshold tells
  # them apart. These costs take ~50ms, which noise cannot forge in either
  # direction, and the sample count below keeps the whole file to a few
  # seconds.
  @bcrypt_log_rounds 10
  @argon2_costs [m_cost: 14, t_cost: 4]

  # Pairs are measured alternately rather than as two blocks: a burst of load
  # landing on one block skews that block alone, whereas a burst inside a pair
  # moves both halves together. The median then discards a pair that got hit.
  #
  # Five pairs, not three: the median of three survives one skewed pair and no
  # more, and the precommit gate runs several test partitions plus dialyzer,
  # credo and sobelow as separate OS processes on the same cores, which is
  # enough to hit two of three. Five leaves the median two spares.
  @pairs 5

  # An unknown address must run a dummy of each hash, and an account must pay
  # for the kind it does not hold, or how quickly a sign-in is refused tells an
  # attacker which addresses have an account. Nothing about a dummy hash is
  # observable except the time it takes, so time is what this measures.
  #
  # One kind is made expensive at a time, so a missing half is the dominant
  # cost of its case rather than a fraction of the other half's.
  describe "authenticate_user/3" do
    for expensive <- [:bcrypt, :argon2], stored <- [:bcrypt, :argon2] do
      test "an unknown address costs the same as a wrong password for a #{stored} account " <>
             "(#{expensive} expensive)" do
        make_expensive(unquote(expensive))
        hash = hash(unquote(stored), "RealPass123!")

        # Discard one pair: the first calls pay one-off warm-up costs.
        time_wrong_password(hash)
        time_unknown_address()

        ratios = for _pair <- 1..@pairs, do: time_unknown_address() / time_wrong_password(hash)
        ratio = median(ratios)

        # With every hash in place the ratio is close to 1. A missing dummy
        # moves it below 0.02 (absent for the unknown address) or above 50
        # (absent for the account), so the bounds sit an order of magnitude
        # from 1, which load on the machine does not reach: a wrong password
        # also writes to the lockout tracker and emits a second structured
        # log, and pairs as low as 0.207 have been seen on a healthy build.
        assert ratio > 0.1 and ratio < 10,
               "an unknown address answered #{Float.round(ratio, 3)}x as slowly as a wrong " <>
                 "password (pairs #{inspect(Enum.map(ratios, &Float.round(&1, 3)))}); a dummy " <>
                 "hash is missing, leaking which addresses have accounts"
      end
    end
  end

  defp make_expensive(:bcrypt), do: with_config(:bcrypt_elixir, log_rounds: @bcrypt_log_rounds)
  defp make_expensive(:argon2), do: with_scoped_config(:tymeslot, Password, @argon2_costs)

  defp hash(:bcrypt, password), do: Bcrypt.hash_pwd_salt(password)
  defp hash(:argon2, password), do: Password.hash_password(password)

  # Every sample uses a fresh address: the rate limiter keys on the email, so
  # reusing one would short-circuit into its own, much faster path.
  defp time_wrong_password(hash) do
    user = insert(:user, password_hash: hash)

    {microseconds, {:error, :invalid_password, _message}} =
      :timer.tc(fn -> Authentication.authenticate_user(user.email, "WrongPass123!") end)

    microseconds
  end

  defp time_unknown_address do
    email = "missing-#{System.unique_integer([:positive])}@example.com"

    {microseconds, {:error, :not_found, _message}} =
      :timer.tc(fn -> Authentication.authenticate_user(email, "WrongPass123!") end)

    microseconds
  end

  defp median(ratios) do
    ratios |> Enum.sort() |> Enum.at(div(length(ratios), 2))
  end
end
