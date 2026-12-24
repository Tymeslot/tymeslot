defmodule Tymeslot.Auth.ClearSignupIpMigrationsTest do
  @moduledoc """
  Drives the two migrations that empty `users.signup_ip`:
  `20261002051715_clear_signup_ip_of_verified_users`, which spares unverified
  accounts, and `20261221164747_clear_signup_ip_of_all_users`, which does not.

  The migration modules are loaded from `priv` and run through
  `Ecto.Migrator`; see `Tymeslot.Test.MigrationRunner`. `UserSchema` has no
  such field, so the column is read and written by table name.
  """
  use Tymeslot.DataCase, async: false

  @moduletag :database
  @moduletag :migrations
  @moduletag :auth
  @moduletag sync: :migrations

  import Ecto.Query

  alias Tymeslot.Repo
  alias Tymeslot.Test.MigrationRunner

  setup do
    %{
      verified: insert_with_signup_ip(:user, "203.0.113.7"),
      pending: insert_with_signup_ip(:unverified_user, "198.51.100.4")
    }
  end

  test "the first clears signup_ip on verified accounts only", context do
    MigrationRunner.replay!(20_261_002_051_715)

    assert signup_ip(context.verified) == nil
    assert signup_ip(context.pending) == "198.51.100.4"
  end

  test "the second clears it on every account", context do
    MigrationRunner.replay!(20_261_221_164_747)

    assert signup_ip(context.verified) == nil
    assert signup_ip(context.pending) == nil
  end

  defp insert_with_signup_ip(factory, address) do
    %{id: id} = insert(factory)

    {1, _rows} =
      Repo.update_all(from(u in "users", where: u.id == ^id), set: [signup_ip: address])

    id
  end

  defp signup_ip(id), do: Repo.one!(from(u in "users", where: u.id == ^id, select: u.signup_ip))
end
