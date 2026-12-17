defmodule Tymeslot.Auth.AccountDeletion.TelemetryTest do
  @moduledoc """
  The account-deletion events, driven through the entry points that start and
  finish a deletion: the user's own request and restore, the operator's
  deletion, the deletion job and the purge of abandoned sign-ups.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :auth
  @moduletag :integration

  import Ecto.Query, only: [from: 2]
  import Tymeslot.AuthTestHelpers, only: [isolated_request_opts: 0]
  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 2]
  import Tymeslot.Factory

  alias Tymeslot.Auth.AccountDeletion
  alias Tymeslot.Auth.Invitations
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Repo
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.Workers.AccountDeletionWorker

  @deletion [:tymeslot, :auth, :account_deletion]
  @admin_action [:tymeslot, :admin, :action]
  @password "Password123!"

  setup do
    with_scoped_config(:tymeslot,
      account_deletion_grace_days: 14,
      collect_deletion_feedback: true,
      account_deletion_hook: nil,
      enable_admin_ui: true
    )

    {:ok, ref: TelemetryCapture.attach([@deletion, @admin_action])}
  end

  defp request(user, params),
    do: AccountDeletion.request_account_deletion(user, params, isolated_request_opts())

  defp pending_user(due_at) do
    insert(:user,
      deletion_requested_at: DateTime.add(due_at, -14, :day),
      deletion_scheduled_at: due_at
    )
  end

  describe "requested and restored" do
    test "a request carries the exit-feedback reason", %{ref: ref} do
      user = insert(:user)

      assert {:ok, _pending} =
               request(user, %{"current_password" => @password, "reason" => "too_expensive"})

      assert_received {@deletion, ^ref, %{count: 1},
                       %{stage: :requested, trigger: :user, reason: "too_expensive"}}
    end

    test "a request with no feedback, or one the dialog does not offer, has no reason", %{
      ref: ref
    } do
      assert {:ok, _pending} = request(insert(:user), %{"current_password" => @password})

      assert_received {@deletion, ^ref, %{count: 1},
                       %{stage: :requested, trigger: :user, reason: :none}}

      assert {:ok, _pending} =
               request(insert(:user), %{"current_password" => @password, "reason" => "made up"})

      assert_received {@deletion, ^ref, %{count: 1},
                       %{stage: :requested, trigger: :user, reason: :none}}
    end

    test "a repeated request and a refused one count nothing more", %{ref: ref} do
      user = insert(:user)
      params = %{"current_password" => @password}

      assert {:error, %{current_password: _message}} =
               request(user, %{"current_password" => "WrongPass123!"})

      refute_received {@deletion, ^ref, _measurements, _metadata}

      assert {:ok, pending} = request(user, params)
      assert_received {@deletion, ^ref, %{count: 1}, %{stage: :requested}}

      assert {:ok, _again} = request(pending, params)
      refute_received {@deletion, ^ref, _measurements, _metadata}
    end

    test "a restore is counted, and a refused one is not", %{ref: ref} do
      user = pending_user(DateTime.add(DateTime.utc_now(:second), 7, :day))

      assert {:ok, restored} = AccountDeletion.restore_account(user)

      assert_received {@deletion, ^ref, %{count: 1},
                       %{stage: :restored, trigger: :user, reason: :none}}

      assert {:error, :not_pending} = AccountDeletion.restore_account(restored)
      refute_received {@deletion, ^ref, _measurements, _metadata}
    end
  end

  describe "an operator's deletion" do
    test "is a request by the operator and the admin action that made it", %{ref: ref} do
      admin = insert(:user, is_admin: true)
      target = insert(:user)

      assert {:ok, _pending} = AccountDeletion.delete_account_now(admin, target.id)

      assert_received {@deletion, ^ref, %{count: 1},
                       %{stage: :requested, trigger: :operator, reason: :none}}

      assert_received {@admin_action, ^ref, %{count: 1}, %{action: :delete_user}}
    end

    test "that is refused counts nothing", %{ref: ref} do
      admin = insert(:user, is_admin: true)

      assert {:error, :self} = AccountDeletion.delete_account_now(admin, admin.id)

      refute_received {@deletion, ^ref, _measurements, _metadata}
      refute_received {@admin_action, ^ref, _measurements, _metadata}
    end

    test "cancelling an invitation is not an operator deletion", %{ref: ref} do
      admin = insert(:user, is_admin: true)
      {:ok, invitee} = Invitations.invite(admin, "mistyped@example.com")

      assert {:ok, _revoked} = Invitations.revoke(admin, invitee.id)

      assert_received {@admin_action, ^ref, %{count: 1}, %{action: :revoke_invitation}}
      refute_received {@admin_action, ^ref, _measurements, %{action: :delete_user}}
      refute_received {@deletion, ^ref, _measurements, _metadata}

      assert [job] = all_enqueued(worker: AccountDeletionWorker, args: %{"user_id" => invitee.id})
      assert job.args["trigger"] == "invitation_revoked"

      assert :ok = perform_job(AccountDeletionWorker, job.args)

      assert_received {@deletion, ^ref, %{count: 1},
                       %{stage: :completed, trigger: :invitation_revoked, reason: :none}}

      refute Repo.get(UserSchema, invitee.id)
    end

    test "is completed by the job it queued, as the operator's deletion", %{ref: ref} do
      admin = insert(:user, is_admin: true)
      target = insert(:user)
      {:ok, _pending} = AccountDeletion.delete_account_now(admin, target.id)

      assert [job] = all_enqueued(worker: AccountDeletionWorker, args: %{"user_id" => target.id})
      assert job.args["trigger"] == "operator"

      assert :ok = perform_job(AccountDeletionWorker, job.args)

      assert_received {@deletion, ^ref, %{count: 1},
                       %{stage: :completed, trigger: :operator, reason: :none}}

      refute Repo.get(UserSchema, target.id)
    end
  end

  describe "completed" do
    test "a user's own deletion is completed as theirs, not as the grace period running out", %{
      ref: ref
    } do
      user = insert(:user)
      assert {:ok, _pending} = request(user, %{"current_password" => @password})

      assert [job] = all_enqueued(worker: AccountDeletionWorker, args: %{"user_id" => user.id})
      assert job.args["trigger"] == "user"

      # The job runs once the grace period is over.
      Repo.update_all(
        from(u in UserSchema, where: u.id == ^user.id),
        set: [deletion_scheduled_at: DateTime.add(DateTime.utc_now(:second), -60, :second)]
      )

      assert :ok = perform_job(AccountDeletionWorker, job.args)

      assert_received {@deletion, ^ref, %{count: 1},
                       %{stage: :completed, trigger: :user, reason: :none}}

      refute Repo.get(UserSchema, user.id)
    end

    test "a job queued without a trigger, or with one nobody knows, reads as the grace period", %{
      ref: ref
    } do
      user = pending_user(DateTime.add(DateTime.utc_now(:second), -60, :second))

      assert :ok = perform_job(AccountDeletionWorker, %{"user_id" => user.id, "trigger" => "x"})

      assert_received {@deletion, ^ref, %{count: 1},
                       %{stage: :completed, trigger: :grace_elapsed, reason: :none}}
    end

    test "a deletion whose grace period ran out is counted once", %{ref: ref} do
      user = pending_user(DateTime.add(DateTime.utc_now(:second), -60, :second))

      assert :ok = perform_job(AccountDeletionWorker, %{"user_id" => user.id})

      assert_received {@deletion, ^ref, %{count: 1},
                       %{stage: :completed, trigger: :grace_elapsed, reason: :none}}

      assert :ok = perform_job(AccountDeletionWorker, %{"user_id" => user.id})
      refute_received {@deletion, ^ref, _measurements, _metadata}
    end

    test "an account that is not yet due is not counted", %{ref: ref} do
      user = pending_user(DateTime.add(DateTime.utc_now(:second), 3, :day))

      assert {:snooze, _seconds} = perform_job(AccountDeletionWorker, %{"user_id" => user.id})

      refute_received {@deletion, ^ref, _measurements, _metadata}
    end

    test "each abandoned sign-up purged is counted", %{ref: ref} do
      for _sign_up <- 1..2,
          do:
            insert(:unverified_user,
              inserted_at: DateTime.add(DateTime.utc_now(:second), -400, :day)
            )

      assert {2, nil} = AccountDeletion.purge_unverified_accounts(30)

      for _purged <- 1..2 do
        assert_received {@deletion, ^ref, %{count: 1},
                         %{stage: :completed, trigger: :abandoned_signup, reason: :none}}
      end

      refute_received {@deletion, ^ref, _measurements, _metadata}
    end
  end
end
