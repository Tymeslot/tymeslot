defmodule Tymeslot.Auth.PasswordSessionRaceTest do
  @moduledoc """
  A sign-in with the old password while the password is reset or changed, on
  real connections staged by `Tymeslot.Test.RaceConductor` (see its moduledoc
  for why the module is synchronous and why `on_exit` deletes what it
  committed). Whichever comes first, no session opened with the old password
  outlives it.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :auth
  @moduletag :integration
  @moduletag sync: :sandbox

  import Ecto.Query, only: [from: 2]
  import Tymeslot.Factory
  import Tymeslot.Test.RaceConductor, only: [lock_of: 1, overlapping: 3, unboxed: 1]

  alias Ecto.UUID

  alias Tymeslot.Auth.{
    AccountTokens,
    PasswordReset,
    PasswordUpdate,
    Session,
    UserSchema,
    UserSessionSchema
  }

  alias Tymeslot.Repo
  alias Tymeslot.Security.Password
  alias Tymeslot.Test.RaceConductor

  @old "OldPassword123!"
  @new "NewPassword456!"

  setup do
    user =
      unboxed(fn ->
        insert(:user,
          email: "race-#{UUID.generate()}@example.com",
          password_hash: Password.hash_password(@old)
        )
      end)

    on_exit(fn ->
      unboxed(fn -> Repo.delete_all(from(u in UserSchema, where: u.id == ^user.id)) end)
    end)

    RaceConductor.attach_parking()

    %{user: user}
  end

  for change <- [:reset, :update] do
    describe "a password #{change}" do
      @describetag change: change

      test "refuses a sign-in that verified the old password before it", %{
        user: user,
        change: change
      } do
        change = change_password(change, user)

        {changed, signed_in} =
          overlapping(change, lock_of("users"), fn ->
            Session.create_password_session(user, @old)
          end)

        assert elem(changed, 0) == :ok
        assert {:error, :invalid_password, _message} = signed_in
        assert sessions(user) == []
      end

      test "ends the session of a sign-in that came just before it", %{
        user: user,
        change: change
      } do
        change = change_password(change, user)

        {signed_in, changed} =
          overlapping(
            fn -> Session.create_password_session(user, @old) end,
            lock_of("users"),
            change
          )

        assert {:ok, _token} = signed_in
        assert elem(changed, 0) == :ok
        assert sessions(user) == []
      end
    end
  end

  defp change_password(:reset, user) do
    {:ok, _user, token} = unboxed(fn -> AccountTokens.issue(:reset, user) end)
    fn -> PasswordReset.reset_password(token, @new, @new, []) end
  end

  defp change_password(:update, user),
    do: fn -> PasswordUpdate.update_user_password(user, @old, @new, @new, []) end

  defp sessions(user),
    do: unboxed(fn -> Repo.all(from(s in UserSessionSchema, where: s.user_id == ^user.id)) end)
end
