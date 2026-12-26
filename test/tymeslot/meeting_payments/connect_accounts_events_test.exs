defmodule Tymeslot.MeetingPayments.ConnectAccountsEventsTest do
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :database
  @moduletag :payments

  alias Tymeslot.MeetingPayments.ConnectAccountQueries
  alias Tymeslot.MeetingPayments.ConnectAccountRetirement
  alias Tymeslot.MeetingPayments.ConnectAccounts
  alias Tymeslot.MeetingPayments.Provider.Account
  alias Tymeslot.MeetingPayments.Workers.ResyncConnectAccount
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Workers.SendConnectAccountRestricted

  describe "apply_account_event/2" do
    test "updates capability flags from a reported account" do
      user = insert(:user)
      {:ok, account} = ConnectAccountQueries.insert_placeholder(user.id)

      {:ok, _updated} =
        ConnectAccountQueries.update(account, %{
          provider_account_id: "acct_EVENT",
          status: :active
        })

      reported = %Account{
        provider: :stripe,
        id: "acct_EVENT",
        charges_enabled: true,
        payouts_enabled: true,
        details_submitted: true,
        disabled_reason: nil
      }

      assert :ok = ConnectAccounts.apply_account_event(reported, DateTime.utc_now(:second))

      reloaded = ConnectAccountQueries.live_for_user(user.id)
      assert reloaded.charges_enabled == true
      assert reloaded.payouts_enabled == true
      assert reloaded.details_submitted == true
    end

    test "returns the rejected changeset and leaves the row unchanged when the update fails" do
      user = insert(:user)
      {:ok, account} = ConnectAccountQueries.insert_placeholder(user.id)

      {:ok, _updated} =
        ConnectAccountQueries.update(account, %{
          provider_account_id: "acct_REJECTED",
          status: :active
        })

      reported = %Account{
        provider: :stripe,
        id: "acct_REJECTED",
        charges_enabled: "not-a-boolean",
        payouts_enabled: true,
        details_submitted: true,
        disabled_reason: nil
      }

      assert {:error, %Ecto.Changeset{errors: errors}} =
               ConnectAccounts.apply_account_event(reported, DateTime.utc_now(:second))

      assert Keyword.has_key?(errors, :charges_enabled)

      reloaded = ConnectAccountQueries.live_for_user(user.id)
      refute reloaded.payouts_enabled
      assert reloaded.last_account_event_at == nil
    end

    test "ignores events for unknown accounts" do
      reported = %Account{
        provider: :stripe,
        id: "acct_UNKNOWN",
        charges_enabled: true,
        payouts_enabled: true,
        details_submitted: true,
        disabled_reason: nil
      }

      assert :ok = ConnectAccounts.apply_account_event(reported, DateTime.utc_now(:second))
    end

    test "enqueues a restriction email when disabled_reason transitions from nil to a value" do
      user = insert(:user)
      {:ok, account} = ConnectAccountQueries.insert_placeholder(user.id)

      {:ok, _updated} =
        ConnectAccountQueries.update(account, %{
          provider_account_id: "acct_RESTRICT",
          status: :active,
          disabled_reason: nil
        })

      reported = %Account{
        provider: :stripe,
        id: "acct_RESTRICT",
        charges_enabled: false,
        payouts_enabled: false,
        details_submitted: true,
        disabled_reason: "requirements.past_due"
      }

      assert :ok = ConnectAccounts.apply_account_event(reported, DateTime.utc_now(:second))

      reloaded = ConnectAccountQueries.live_for_user(user.id)

      assert_enqueued(
        worker: SendConnectAccountRestricted,
        args: %{
          connect_account_id: reloaded.id,
          user_id: user.id,
          stripe_account_id: "acct_RESTRICT",
          disabled_reason: "requirements.past_due"
        }
      )
    end

    test "does not enqueue a restriction email while onboarding is still unsubmitted" do
      user = insert(:user)
      {:ok, account} = ConnectAccountQueries.insert_placeholder(user.id)

      {:ok, _updated} =
        ConnectAccountQueries.update(account, %{
          provider_account_id: "acct_UNSUBMITTED",
          status: :active,
          disabled_reason: nil
        })

      # Stripe stamps a brand-new account with past_due before the host finishes
      # onboarding — that is not a restriction the host should be emailed about.
      reported = %Account{
        provider: :stripe,
        id: "acct_UNSUBMITTED",
        charges_enabled: false,
        payouts_enabled: false,
        details_submitted: false,
        disabled_reason: "requirements.past_due"
      }

      assert :ok = ConnectAccounts.apply_account_event(reported, DateTime.utc_now(:second))

      refute_enqueued(worker: SendConnectAccountRestricted)
    end

    test "does not enqueue a restriction email when disabled_reason is unchanged" do
      user = insert(:user)
      {:ok, account} = ConnectAccountQueries.insert_placeholder(user.id)

      {:ok, _updated} =
        ConnectAccountQueries.update(account, %{
          provider_account_id: "acct_SAME",
          status: :active,
          disabled_reason: "requirements.past_due"
        })

      reported = %Account{
        provider: :stripe,
        id: "acct_SAME",
        charges_enabled: false,
        payouts_enabled: false,
        details_submitted: true,
        disabled_reason: "requirements.past_due"
      }

      assert :ok = ConnectAccounts.apply_account_event(reported, DateTime.utc_now(:second))

      refute_enqueued(worker: SendConnectAccountRestricted)
    end

    test "enqueues a restriction email when disabled_reason changes between two values" do
      user = insert(:user)
      {:ok, account} = ConnectAccountQueries.insert_placeholder(user.id)

      {:ok, _updated} =
        ConnectAccountQueries.update(account, %{
          provider_account_id: "acct_CHANGE",
          status: :active,
          disabled_reason: "requirements.past_due"
        })

      reported = %Account{
        provider: :stripe,
        id: "acct_CHANGE",
        charges_enabled: false,
        payouts_enabled: false,
        details_submitted: true,
        disabled_reason: "rejected.fraud"
      }

      assert :ok = ConnectAccounts.apply_account_event(reported, DateTime.utc_now(:second))

      assert_enqueued(
        worker: SendConnectAccountRestricted,
        args: %{
          disabled_reason: "rejected.fraud",
          previous_disabled_reason: "requirements.past_due"
        }
      )
    end

    test "does not enqueue a restriction email when disabled_reason clears (non-nil → nil)" do
      user = insert(:user)
      {:ok, account} = ConnectAccountQueries.insert_placeholder(user.id)

      {:ok, _updated} =
        ConnectAccountQueries.update(account, %{
          provider_account_id: "acct_CLEAR",
          status: :active,
          disabled_reason: "requirements.past_due"
        })

      reported = %Account{
        provider: :stripe,
        id: "acct_CLEAR",
        charges_enabled: true,
        payouts_enabled: true,
        details_submitted: true,
        disabled_reason: nil
      }

      assert :ok = ConnectAccounts.apply_account_event(reported, DateTime.utc_now(:second))

      refute_enqueued(worker: SendConnectAccountRestricted)
    end

    test "leaves an out-of-order older event unapplied, and reads the account again" do
      user = insert(:user)
      {:ok, account} = ConnectAccountQueries.insert_placeholder(user.id)

      now = DateTime.utc_now(:second)

      {:ok, _updated} =
        ConnectAccountQueries.update(account, %{
          provider_account_id: "acct_OOO",
          status: :active,
          charges_enabled: true,
          last_account_event_at: now
        })

      older = DateTime.add(now, -3600, :second)

      reported = %Account{
        provider: :stripe,
        id: "acct_OOO",
        charges_enabled: false,
        payouts_enabled: false,
        details_submitted: false,
        disabled_reason: nil
      }

      assert :ok = ConnectAccounts.apply_account_event(reported, older)

      reloaded = ConnectAccountQueries.live_for_user(user.id)
      assert reloaded.charges_enabled == true
      assert reloaded.last_account_event_at == now
      assert [_reread] = rereads("acct_OOO")
    end

    # Stripe stamps events to the second, so which of the two is the newer
    # cannot be told from them.
    test "applies an event of the same second as the last one, and reads the account again" do
      user = insert(:user)
      event_at = DateTime.utc_now(:second)

      insert(:connect_account,
        user: user,
        provider_account_id: "acct_SAME_SECOND",
        charges_enabled: false,
        last_account_event_at: event_at
      )

      reported = %Account{
        provider: :stripe,
        id: "acct_SAME_SECOND",
        charges_enabled: true,
        payouts_enabled: true,
        details_submitted: true,
        disabled_reason: nil
      }

      assert :ok = ConnectAccounts.apply_account_event(reported, event_at)

      assert ConnectAccountQueries.live_for_user(user.id).charges_enabled
      assert [%{scheduled_at: due}] = rereads("acct_SAME_SECOND")
      # Its own read has to be stamped later than the event it settles.
      assert DateTime.diff(due, event_at) >= 1
    end

    # The clearing of a restriction delivered before the restriction itself.
    test "a restriction of the same second is emailed only after the account is read again" do
      user = insert(:user)
      event_at = DateTime.utc_now(:second)

      insert(:connect_account,
        user: user,
        provider_account_id: "acct_LIFTED",
        details_submitted: true,
        last_account_event_at: event_at
      )

      restricted = %Account{
        provider: :stripe,
        id: "acct_LIFTED",
        charges_enabled: false,
        payouts_enabled: false,
        details_submitted: true,
        disabled_reason: "requirements.past_due"
      }

      assert :ok = ConnectAccounts.apply_account_event(restricted, event_at)

      assert [reread] = rereads("acct_LIFTED")
      assert [email] = all_enqueued(worker: SendConnectAccountRestricted)
      assert DateTime.diff(email.scheduled_at, reread.scheduled_at) >= 30

      # What the second read finds.
      current = %Account{
        restricted
        | charges_enabled: true,
          payouts_enabled: true,
          disabled_reason: nil
      }

      assert :ok =
               ConnectAccounts.apply_account_event(current, DateTime.add(event_at, 2, :second))

      assert {:discard, "restriction lifted"} =
               perform_job(SendConnectAccountRestricted, email.args)
    end

    test "a newer event needs no second read of the account" do
      user = insert(:user)
      now = DateTime.utc_now(:second)

      insert(:connect_account,
        user: user,
        provider_account_id: "acct_NEWER",
        last_account_event_at: DateTime.add(now, -1, :second)
      )

      reported = %Account{
        provider: :stripe,
        id: "acct_NEWER",
        charges_enabled: true,
        payouts_enabled: true,
        details_submitted: true,
        disabled_reason: nil
      }

      assert :ok = ConnectAccounts.apply_account_event(reported, now)
      assert ConnectAccountQueries.live_for_user(user.id).charges_enabled
      assert rereads("acct_NEWER") == []
    end

    test "a restriction whose email cannot be queued is not recorded, so a redelivery tells the host" do
      user = insert(:user)
      insert(:connect_account, user: user, provider_account_id: "acct_UNQUEUED")
      event_at = DateTime.utc_now(:second)

      reported = %Account{
        provider: :stripe,
        id: "acct_UNQUEUED",
        charges_enabled: false,
        payouts_enabled: false,
        details_submitted: true,
        disabled_reason: "requirements.past_due"
      }

      JobRefusal.with_refused_inserts(
        JobRefusal.worker(SendConnectAccountRestricted),
        :queue_not_available,
        fn ->
          assert {:error, :queue_not_available} =
                   ConnectAccounts.apply_account_event(reported, event_at)
        end
      )

      assert %{disabled_reason: nil, last_account_event_at: nil} =
               ConnectAccountQueries.live_for_user(user.id)

      assert :ok = ConnectAccounts.apply_account_event(reported, event_at)
      assert [_email] = all_enqueued(worker: SendConnectAccountRestricted)
    end

    test "enqueues one restriction email when the same event is applied twice" do
      user = insert(:user)
      {:ok, account} = ConnectAccountQueries.insert_placeholder(user.id)

      {:ok, _updated} =
        ConnectAccountQueries.update(account, %{
          provider_account_id: "acct_REPLAY",
          status: :active,
          disabled_reason: nil
        })

      # Stripe replays carry the same envelope `created` timestamp.
      event_at = DateTime.utc_now(:second)

      reported = %Account{
        provider: :stripe,
        id: "acct_REPLAY",
        charges_enabled: false,
        payouts_enabled: false,
        details_submitted: true,
        disabled_reason: "requirements.past_due"
      }

      assert :ok = ConnectAccounts.apply_account_event(reported, event_at)
      # The second finds the reason unchanged.
      assert :ok = ConnectAccounts.apply_account_event(reported, event_at)

      assert [_single_job] =
               all_enqueued(
                 worker: SendConnectAccountRestricted,
                 args: %{stripe_account_id: "acct_REPLAY"}
               )
    end

    test "is a no-op for a stripe_account_id belonging to a soft-deleted account" do
      user = insert(:user)
      {:ok, account} = ConnectAccountQueries.insert_placeholder(user.id)

      {:ok, _updated} =
        ConnectAccountQueries.update(account, %{
          provider_account_id: "acct_DELETED",
          status: :active,
          charges_enabled: true
        })

      ConnectAccountRetirement.disconnect(user)

      reported = %Account{
        provider: :stripe,
        id: "acct_DELETED",
        charges_enabled: false,
        payouts_enabled: false,
        details_submitted: false,
        disabled_reason: nil
      }

      assert :ok = ConnectAccounts.apply_account_event(reported, DateTime.utc_now(:second))
      # The deleted row must not have been updated.
      refute ConnectAccountQueries.live_for_user(user.id)
      refute_enqueued(worker: SendConnectAccountRestricted)
    end
  end

  defp rereads(account_id),
    do: all_enqueued(worker: ResyncConnectAccount, args: %{stripe_account_id: account_id})
end
