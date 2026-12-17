defmodule Tymeslot.AccountLimits.SendingBudgetTest do
  @moduledoc """
  The budget on invitations an account sends to addresses it types: counted
  per address, sized by the account's standing, refused whole, and capped
  per address across every account.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :security

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.Test.ClockHelpers

  alias Tymeslot.AccountLimits.AccountStanding
  alias Tymeslot.AccountLimits.SendingBudget
  alias Tymeslot.Security.RateLimiter

  @now ~U[2026-12-10 12:00:00Z]

  defmodule TrustAll do
    @moduledoc false
    @behaviour AccountStanding

    @impl AccountStanding
    def tier(_user), do: :trusted
  end

  setup do
    freeze_clock(@now)
    %{user: insert(:user, inserted_at: @now)}
  end

  defp addresses(count, prefix \\ "guest"),
    do: for(n <- 1..count, do: "#{prefix}#{n}@example.com")

  defp room(user, budget \\ :sending_budget_new), do: RateLimiter.remaining(budget, user.id)

  describe "charge/2 for a new account" do
    test "takes 30 addresses an hour, whatever the number of actions", %{user: user} do
      assert :ok = SendingBudget.charge(user.id, addresses(25))
      assert :ok = SendingBudget.charge(user.id, addresses(5, "more"))

      assert {:error, :sending_limit, message} =
               SendingBudget.charge(user.id, ["one-more@example.com"])

      assert message ==
               "You have reached your sending limit for invitations. Please try again later."
    end

    test "counts an address once, however it is written", %{user: user} do
      assert :ok =
               SendingBudget.charge(user.id, [
                 "Ada@Example.com",
                 " ada@example.com ",
                 "",
                 "grace@example.com"
               ])

      assert room(user) == 28
    end

    test "refuses a list that does not fit whole, charging nothing and saying what fits", %{
      user: user
    } do
      assert :ok = SendingBudget.charge(user.id, addresses(29))

      assert {:error, :sending_limit, message} =
               SendingBudget.charge(user.id, ["late1@example.com", "late2@example.com"])

      assert message =~ "you can invite 1 more person for now"
      assert room(user) == 1
      assert RateLimiter.remaining(:first_contact_recipient_new, "late1@example.com") == 5
    end

    test "charges nothing for an empty list", %{user: user} do
      assert :ok = SendingBudget.charge(user.id, [])
      assert room(user) == 30
    end
  end

  describe "charge/2 by standing" do
    test "gives an established account 200 an hour" do
      user = insert(:user, inserted_at: DateTime.add(@now, -8, :day))

      assert :ok = SendingBudget.charge(user.id, addresses(50))
      assert room(user, :sending_budget_established) == 150
      assert room(user, :sending_budget_new) == 0
    end

    test "gives a trusted account 500 an hour", %{user: user} do
      with_scoped_config(:tymeslot, :account_standing_resolver, TrustAll)

      assert :ok = SendingBudget.charge(user.id, addresses(250))
      assert room(user, :sending_budget_trusted) == 250
    end

    test "keeps what a new account spent once it is established", %{user: user} do
      assert :ok = SendingBudget.charge(user.id, addresses(30))

      freeze_clock(DateTime.add(@now, 7, :day))
      assert room(user, :sending_budget_established) == 170
    end
  end

  describe "the limit per address" do
    test "refuses an address that has had five invitations this hour from other accounts",
         %{user: user} do
      for _n <- 1..5 do
        sender = insert(:user, inserted_at: @now)
        assert :ok = SendingBudget.charge(sender.id, ["popular@example.com"])
      end

      assert {:error, :sending_limit, message} =
               SendingBudget.charge(user.id, ["popular@example.com", "fresh@example.com"])

      assert message ==
               "popular@example.com has been sent too many invitations recently. Please try again later."

      assert room(user) == 30
      assert RateLimiter.remaining(:first_contact_recipient_new, "fresh@example.com") == 5
    end

    test "lets an established account go to 20 invitations an hour to one address" do
      sender = insert(:user, inserted_at: DateTime.add(@now, -8, :day))

      for _n <- 1..20 do
        assert :ok = SendingBudget.charge(sender.id, ["popular@example.com"])
      end

      assert {:error, :sending_limit, _message} =
               SendingBudget.charge(sender.id, ["popular@example.com"])
    end

    test "holds a new account to five, counting what established accounts sent", %{user: user} do
      sender = insert(:user, inserted_at: DateTime.add(@now, -8, :day))

      for _n <- 1..5 do
        assert :ok = SendingBudget.charge(sender.id, ["popular@example.com"])
      end

      assert {:error, :sending_limit, _message} =
               SendingBudget.charge(user.id, ["popular@example.com"])

      assert :ok = SendingBudget.charge(sender.id, ["popular@example.com"])
    end

    test "follows the configured limit for the sender's standing", %{user: user} do
      budget = Application.fetch_env!(:tymeslot, :sending_budget)

      with_scoped_config(
        :tymeslot,
        :sending_budget,
        Keyword.update!(budget, :new, &Keyword.merge(&1, per_recipient_hour: 1))
      )

      assert :ok = SendingBudget.charge(user.id, ["once@example.com"])

      assert {:error, :sending_limit, _message} =
               SendingBudget.charge(user.id, ["once@example.com"])
    end

    test "is charged once per invitation", %{user: user} do
      other = insert(:user, inserted_at: @now)

      assert :ok = SendingBudget.charge(user.id, ["shared@example.com"])
      assert :ok = SendingBudget.charge(other.id, ["Shared@Example.com"])

      assert RateLimiter.remaining(:first_contact_recipient_new, "shared@example.com") == 3
    end
  end

  describe "charge/2 at the edge of the allowance" do
    test "says when the invitations could not fit even in an unspent budget", %{user: user} do
      assert {:error, :sending_limit, message} = SendingBudget.charge(user.id, addresses(31))

      assert message ==
               "That is more people than a new account can invite at once: up to 30 people. " <>
                 "Invite fewer people, or try again once your account is older."

      assert room(user) == 30
    end

    test "says what is left when the invitations would fit an unspent budget", %{user: user} do
      assert :ok = SendingBudget.charge(user.id, addresses(5))

      assert {:error, :sending_limit, message} = SendingBudget.charge(user.id, addresses(30, "x"))
      assert message =~ "you can invite 25 more people for now"
    end

    test "names the account's own allowance past the new-account standing" do
      user = insert(:user, inserted_at: DateTime.add(@now, -8, :day))

      assert {:error, :sending_limit, message} = SendingBudget.charge(user.id, addresses(201))

      assert message ==
               "That is more people than your account can invite at once: up to 200 people. " <>
                 "Invite fewer people."
    end
  end

  describe "charge_new_recipients/3" do
    test "charges only the addresses never charged for the event", %{user: user} do
      assert :ok = SendingBudget.charge(user.id, ["ada@example.com"], "event-1")
      assert room(user) == 29

      assert :ok =
               SendingBudget.charge_new_recipients(
                 user.id,
                 ["ADA@example.com", "ben@example.com"],
                 "event-1"
               )

      assert room(user) == 28

      assert :ok =
               SendingBudget.charge_new_recipients(
                 user.id,
                 ["ada@example.com", "ben@example.com"],
                 "event-1"
               )

      assert room(user) == 28
    end

    test "charges again for another event the account lists the address on", %{user: user} do
      assert :ok = SendingBudget.charge(user.id, ["ada@example.com"], "event-1")

      assert :ok = SendingBudget.charge_new_recipients(user.id, ["ada@example.com"], "event-2")
      assert room(user) == 28
      assert RateLimiter.remaining(:first_contact_recipient_new, "ada@example.com") == 3
    end

    test "charges every time for an event with no uid, recording nothing", %{user: user} do
      assert :ok = SendingBudget.charge_new_recipients(user.id, ["ada@example.com"], nil)
      assert :ok = SendingBudget.charge_new_recipients(user.id, ["ada@example.com"], nil)

      assert room(user) == 28
      assert SendingBudget.charged(user.id, ["ada@example.com"], nil) == []
    end

    test "is refused whole, recording nothing, when the new addresses do not fit", %{user: user} do
      assert :ok = RateLimiter.consume(:sending_budget_new, user.id, 29)

      assert {:error, :sending_limit, _message} =
               SendingBudget.charge_new_recipients(
                 user.id,
                 ["ada@example.com", "ben@example.com"],
                 "event-1"
               )

      assert SendingBudget.charged(user.id, ["ada@example.com", "ben@example.com"], "event-1") ==
               []
    end

    test "counts what another account was charged for as new", %{user: user} do
      other = insert(:user, inserted_at: @now)
      assert :ok = SendingBudget.charge(other.id, ["ada@example.com"], "event-1")

      assert :ok = SendingBudget.charge_new_recipients(user.id, ["ada@example.com"], "event-1")
      assert room(user) == 29
    end
  end

  describe "charge/2" do
    test "records nothing for any event", %{user: user} do
      assert :ok = SendingBudget.charge(user.id, ["ada@example.com"])

      assert SendingBudget.charged(user.id, ["ada@example.com"], "event-1") == []
    end
  end

  describe "record/3" do
    test "records the addresses for the event without charging them", %{user: user} do
      assert :ok = SendingBudget.record(user.id, ["Ada@Example.com"], "event-1")

      assert room(user) == 30
      assert SendingBudget.charged(user.id, ["ada@example.com"], "event-1") == ["ada@example.com"]
      assert SendingBudget.charged(user.id, ["ada@example.com"], "event-2") == []
    end
  end

  describe "charged/3" do
    test "keeps the addresses the account was charged for on the event, as given", %{user: user} do
      assert :ok = SendingBudget.charge(user.id, ["ada@example.com"], "event-1")

      assert SendingBudget.charged(user.id, ["Ada@Example.com", "ben@example.com"], "event-1") ==
               ["Ada@Example.com"]
    end

    test "keeps nothing without an account" do
      assert SendingBudget.charged(nil, ["ada@example.com"], "event-1") == []
    end
  end

  describe "check/2" do
    test "charges nothing when there is room", %{user: user} do
      assert :ok = SendingBudget.check(user.id, addresses(30))

      assert room(user) == 30
      assert RateLimiter.remaining(:first_contact_recipient_new, "guest1@example.com") == 5
    end

    test "answers the refusal charge/2 would, charging nothing", %{user: user} do
      assert :ok = RateLimiter.consume(:sending_budget_new, user.id, 29)

      assert {:error, :sending_limit, message} = SendingBudget.check(user.id, addresses(2))
      assert message =~ "you can invite 1 more person for now"
      assert room(user) == 1
    end

    test "is refused for an address at its own limit", %{user: user} do
      assert :ok = RateLimiter.consume(:first_contact_recipient_new, "full@example.com", 5)

      assert {:error, :sending_limit, message} =
               SendingBudget.check(user.id, ["full@example.com"])

      assert message =~ "full@example.com has been sent too many invitations"
    end
  end

  describe "spend/2" do
    test "charges the account and each address", %{user: user} do
      assert :ok = SendingBudget.spend(user.id, ["ada@example.com", "ben@example.com"])

      assert room(user) == 28
      assert RateLimiter.remaining(:first_contact_recipient_new, "ada@example.com") == 4
    end

    test "never refuses, charging what fits of a spent budget", %{user: user} do
      assert :ok = RateLimiter.consume(:sending_budget_new, user.id, 29)

      assert :ok = SendingBudget.spend(user.id, addresses(3))

      assert room(user) == 0
      assert RateLimiter.remaining(:first_contact_recipient_new, "guest3@example.com") == 4
    end
  end
end
