defmodule Tymeslot.Security.Captcha.SpentChallengeQueriesTest do
  use Tymeslot.DataCase, async: true

  @moduletag :security

  alias Ecto.Adapters.SQL.Sandbox
  alias Tymeslot.Security.Captcha.{SpentChallengeQueries, SpentChallengeSchema}

  defp in_an_hour, do: DateTime.add(DateTime.utc_now(), 3600, :second)

  test "the first spend of a signature succeeds" do
    assert :ok = SpentChallengeQueries.spend("abc", in_an_hour())

    assert [%{signature: "abc"}] = Repo.all(SpentChallengeSchema)
  end

  test "a second spend of the same signature is a replay" do
    assert :ok = SpentChallengeQueries.spend("abc", in_an_hour())
    assert {:error, :replayed} = SpentChallengeQueries.spend("abc", in_an_hour())

    assert Repo.aggregate(SpentChallengeSchema, :count) == 1
  end

  # Inside the sandbox every task shares one connection, so this exercises the
  # on_conflict handling rather than cross-connection atomicity.
  test "concurrent spends of one signature let exactly one through" do
    expires_at = in_an_hour()
    owner = self()

    results =
      1..10
      |> Enum.map(fn _index ->
        Task.async(fn ->
          Sandbox.allow(Repo, owner, self())
          SpentChallengeQueries.spend("same", expires_at)
        end)
      end)
      |> Task.await_many()

    assert Enum.count(results, &(&1 == :ok)) == 1
    assert Enum.count(results, &(&1 == {:error, :replayed})) == 9
  end

  test "purge removes only rows past the cut-off" do
    now = DateTime.utc_now()
    :ok = SpentChallengeQueries.spend("old", DateTime.add(now, -3600, :second))
    :ok = SpentChallengeQueries.spend("fresh", DateTime.add(now, 3600, :second))

    assert SpentChallengeQueries.purge_expired(now) == 1

    assert ["fresh"] = Repo.all(from s in SpentChallengeSchema, select: s.signature)
  end
end
