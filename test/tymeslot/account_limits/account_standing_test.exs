defmodule Tymeslot.AccountLimits.AccountStandingTest do
  @moduledoc """
  An account's standing: new while it is younger than the configured number
  of days, established after, and whatever a configured resolver says.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :security

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.Test.ClockHelpers

  alias Tymeslot.AccountLimits.AccountStanding

  @now ~U[2026-12-10 12:00:00Z]

  defmodule TrustingResolver do
    @moduledoc false
    @behaviour AccountStanding

    @impl AccountStanding
    def tier(%{email: "paying@example.com"}), do: :trusted
    def tier(user), do: AccountStanding.by_age(user)
  end

  setup do
    freeze_clock(@now)
    :ok
  end

  defp aged(days, attrs \\ []),
    do:
      insert(
        :user,
        Keyword.merge([inserted_at: DateTime.add(@now, -days * 86_400 + 60, :second)], attrs)
      )

  describe "tier/1 without a resolver" do
    test "is :established for any account when no number of days is set" do
      without_scoped_config(:tymeslot, :new_account_days)

      assert AccountStanding.tier(insert(:user, inserted_at: @now)) == :established
    end

    test "is :new for an account younger than the seven days the test config sets" do
      assert AccountStanding.tier(aged(7)) == :new
    end

    test "is :established for an account seven days old or older" do
      user = insert(:user, inserted_at: DateTime.add(@now, -7, :day))

      assert AccountStanding.tier(user) == :established
    end

    test "never answers :trusted, however old the account" do
      assert AccountStanding.tier(aged(400)) == :established
    end

    test "follows the configured number of days" do
      with_scoped_config(:tymeslot, :new_account_days, 2)

      assert AccountStanding.tier(insert(:user, inserted_at: DateTime.add(@now, -2, :day))) ==
               :established

      assert AccountStanding.tier(aged(2)) == :new
    end

    test "takes a user's id, and is :new for an id that names no user" do
      user = insert(:user, inserted_at: DateTime.add(@now, -30, :day))

      assert AccountStanding.tier(user.id) == :established
      assert AccountStanding.tier(user.id + 1_000_000) == :new
    end
  end

  describe "tier/1 with a resolver" do
    setup do
      with_scoped_config(:tymeslot, :account_standing_resolver, TrustingResolver)
      :ok
    end

    test "answers what the resolver says" do
      assert AccountStanding.tier(aged(1, email: "paying@example.com")) == :trusted
    end

    test "lets the resolver defer to the age rule" do
      assert AccountStanding.tier(aged(1)) == :new
      assert AccountStanding.tier(aged(30)) == :established
    end
  end
end
