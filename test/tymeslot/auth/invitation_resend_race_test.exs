defmodule Tymeslot.Auth.InvitationResendRaceTest do
  @moduledoc """
  An admin resending an invitation at the moment the invitee accepts it, on
  real connections staged by `Tymeslot.Test.RaceConductor` (see its moduledoc
  for why the module is synchronous and why `on_exit` deletes what it
  committed).
  """

  use Tymeslot.DataCase, async: false

  @moduletag :auth
  @moduletag :integration
  @moduletag sync: :sandbox

  import Ecto.Query, only: [from: 2]
  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]
  import Tymeslot.Factory
  import Tymeslot.Test.RaceConductor, only: [lock_of: 1, overlapping: 3, unboxed: 1]

  alias Ecto.Adapters.SQL
  alias Ecto.UUID
  alias Tymeslot.Auth.{AccountTokens, Invitations, UserSchema}
  alias Tymeslot.Repo
  alias Tymeslot.Test.RaceConductor

  @password "Sup3r-secret!"

  setup do
    with_scoped_config(:tymeslot, :enable_admin_ui, true)

    %{rows: [[last_job_id]]} =
      unboxed(fn -> SQL.query!(Repo, "SELECT coalesce(max(id), 0) FROM oban_jobs", []) end)

    {admin, invited, token} =
      unboxed(fn ->
        admin = insert(:user, email: unique_email(), is_admin: true)
        user = insert(:user, email: unique_email(), verified_at: nil, password_hash: nil)
        {:ok, invited, token} = AccountTokens.issue(:invitation, user)
        {admin, invited, token}
      end)

    on_exit(fn ->
      unboxed(fn ->
        SQL.query!(Repo, "DELETE FROM oban_jobs WHERE id > $1", [last_job_id])
        Repo.delete_all(from(u in UserSchema, where: u.id in ^[admin.id, invited.id]))
      end)
    end)

    RaceConductor.attach_parking()

    %{admin: admin, invited: invited, token: token}
  end

  test "an acceptance that completes while a resend waits stays accepted", %{
    admin: admin,
    invited: invited,
    token: token
  } do
    {accepted, resent} =
      overlapping(
        fn -> Invitations.accept(token, @password, @password, ip: "203.0.113.7") end,
        lock_of("users"),
        fn -> Invitations.resend(admin, invited.id) end
      )

    assert {:ok, _user} = accepted
    assert resent == {:error, :not_invited}

    stored = unboxed(fn -> Repo.get!(UserSchema, invited.id) end)
    assert stored.verified_at
    assert stored.invitation_token_hash == nil
    refute Invitations.pending?(stored)
  end

  defp unique_email, do: "race-#{UUID.generate()}@example.com"
end
