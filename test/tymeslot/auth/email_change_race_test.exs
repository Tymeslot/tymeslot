defmodule Tymeslot.Auth.EmailChangeRaceTest do
  @moduledoc """
  Email changes that overlap one another or a password change, on real
  connections staged by `Tymeslot.Test.RaceConductor` (see its moduledoc for
  why the module is synchronous and why `on_exit` deletes what it committed).
  """

  use Tymeslot.DataCase, async: false

  @moduletag :auth
  @moduletag :integration
  @moduletag sync: :sandbox

  import Ecto.Query, only: [from: 2]
  import Tymeslot.Factory
  import Tymeslot.Test.RaceConductor, only: [lock_of: 1, overlapping: 3, race: 1, unboxed: 1]

  alias Ecto.UUID
  alias Tymeslot.Auth.{AccountTokens, EmailChange, PasswordUpdate, UserSchema}
  alias Tymeslot.Repo
  alias Tymeslot.Security.Password
  alias Tymeslot.Test.RaceConductor

  @password "OldPassword123!"
  @new_password "NewPassword456!"
  @opts [ip: "203.0.113.7", user_agent: "ExUnit"]

  setup do
    [user, rival] =
      unboxed(fn ->
        for _account <- 1..2 do
          insert(:user,
            email: unique_email(),
            password_hash: Password.hash_password(@password)
          )
        end
      end)

    ids = [user.id, rival.id]

    on_exit(fn ->
      unboxed(fn ->
        # The requests and confirmations queue their emails for real.
        Repo.delete_all(
          from(j in Oban.Job, where: fragment("(?->>'user_id')::bigint", j.args) in ^ids)
        )

        Repo.delete_all(from(u in UserSchema, where: u.id in ^ids))
      end)
    end)

    RaceConductor.attach_parking()

    %{user: user, rival: rival, new_email: unique_email()}
  end

  # The second request looks for a rival claim while the first is still
  # uncommitted, so it finds none and only the unique index can refuse it.
  test "two accounts asking for one address at once are answered alike, and one holds it", %{
    user: user,
    rival: rival,
    new_email: new_email
  } do
    {first, second} =
      overlapping(
        fn -> EmailChange.request_email_change(user, new_email, @password, @opts) end,
        &claim_of_address?/1,
        fn -> EmailChange.request_email_change(rival, new_email, @password, @opts) end
      )

    assert {:ok, %UserSchema{}, message} = first
    assert {:ok, %UserSchema{}, ^message} = second

    assert stored(user).pending_email == new_email
    assert stored(rival).pending_email == nil
    assert queued_actions(rival) == []
  end

  test "a link followed twice at once changes the address once", %{
    user: user,
    new_email: new_email
  } do
    {:ok, _user, token} =
      unboxed(fn -> AccountTokens.issue(:email_change, user, %{new_email: new_email}) end)

    results =
      race(
        for _click <- 1..2 do
          fn hold ->
            RaceConductor.arm(hold, &read_by_token?/1, must_park: true)
            EmailChange.verify_email_change(token, @opts)
          end
        end
      )

    assert {[{:ok, changed, _message}], [{:error, {:invalid_token, _refusal}}]} =
             Enum.split_with(results, &(elem(&1, 0) == :ok))

    assert changed.email == new_email
    assert stored(user).email == new_email
  end

  test "a change authorised with a password that is just being replaced is refused", %{
    user: user,
    new_email: new_email
  } do
    {password_changed, requested} =
      overlapping(
        fn ->
          PasswordUpdate.update_user_password(
            user,
            @password,
            @new_password,
            @new_password,
            @opts
          )
        end,
        lock_of("users"),
        fn -> EmailChange.request_email_change(user, new_email, @password, @opts) end
      )

    assert {:ok, _user} = password_changed
    assert {:error, %{current_password: _message}} = requested
    assert stored(user).pending_email == nil
  end

  # The write that claims the address. The sweep of expired claims before it
  # aliases the table (`UPDATE "users" AS u0`), so it does not match.
  defp claim_of_address?(metadata) do
    metadata[:source] == "users" and
      metadata[:query] =~ ~r/^UPDATE "users" SET .*"pending_email" = /
  end

  # Matches the read whether or not it takes the row lock, so that a missing
  # lock shows as a link confirmed twice.
  defp read_by_token?(metadata) do
    metadata[:source] == "users" and
      metadata[:query] =~ ~r/^SELECT .* WHERE .*"email_change_token_hash" = /
  end

  defp stored(user), do: unboxed(fn -> Repo.get!(UserSchema, user.id) end)

  defp queued_actions(user) do
    unboxed(fn ->
      Repo.all(
        from(j in Oban.Job,
          where: fragment("(?->>'user_id')::bigint", j.args) == ^user.id,
          select: fragment("?->>'action'", j.args)
        )
      )
    end)
  end

  defp unique_email, do: "race-#{UUID.generate()}@example.com"
end
