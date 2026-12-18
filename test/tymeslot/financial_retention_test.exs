defmodule Tymeslot.FinancialRetentionTest do
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.StripeConnectTestHelpers, only: [expect_deauthorize: 1]

  @moduletag :database
  @moduletag :payments

  alias Ecto.Changeset
  alias Tymeslot.FinancialRetention
  alias Tymeslot.MeetingPayments.ConnectAccountQueries
  alias Tymeslot.MeetingPayments.Workers.DeauthorizeConnectAccount

  # Providers run in the process that calls `FinancialRetention`: the test's own.
  defmodule RecordingProvider do
    @behaviour Tymeslot.FinancialRetention.Provider

    alias Tymeslot.FinancialRetention.Provider
    alias Tymeslot.Repo

    @impl Provider
    def anonymise_host(user_id, now) do
      send(self(), {__MODULE__, :anonymise_host, user_id, now, Repo.in_transaction?()})
      :ok
    end

    @impl Provider
    def purge_before(cutoff) do
      send(self(), {__MODULE__, :purge_before, cutoff, Repo.in_transaction?()})
      %{ledger_rows_deleted: 3}
    end
  end

  defmodule SecondProvider do
    @behaviour Tymeslot.FinancialRetention.Provider

    alias Tymeslot.FinancialRetention.Provider
    alias Tymeslot.Repo

    @impl Provider
    def anonymise_host(user_id, now) do
      send(self(), {__MODULE__, :anonymise_host, user_id, now, Repo.in_transaction?()})
      :ok
    end

    @impl Provider
    def purge_before(cutoff) do
      send(self(), {__MODULE__, :purge_before, cutoff, Repo.in_transaction?()})
      %{receipts_deleted: 5}
    end
  end

  defmodule RaisingProvider do
    @behaviour Tymeslot.FinancialRetention.Provider

    alias Tymeslot.FinancialRetention.Provider

    @impl Provider
    def anonymise_host(_user_id, _now), do: raise("provider failed")

    @impl Provider
    def purge_before(_cutoff), do: raise("provider failed")
  end

  # The default period is ten years from the end of the calendar year, so the
  # records of 2026 are the last ones kept on 31 December 2036 and the first
  # ones past their period on 1 January 2037.
  @last_day_kept ~U[2036-12-31 23:59:59Z]
  @first_day_purged ~U[2037-01-01 00:00:00Z]
  @end_of_2026 ~U[2026-12-31 23:59:59Z]
  @start_of_2027 ~U[2027-01-01 00:00:00Z]

  describe "anonymise_host/1" do
    test "revokes an OAuth-connected Stripe account once checkouts can have ended" do
      user = insert(:user)

      insert(:connect_account,
        user: user,
        provider_account_id: "acct_RET",
        oauth_connected_at: DateTime.utc_now(:second)
      )

      assert :ok = FinancialRetention.anonymise_host(user.id)

      refute ConnectAccountQueries.live_for_user(user.id)

      assert_enqueued(
        worker: DeauthorizeConnectAccount,
        args: %{stripe_account_id: "acct_RET"},
        scheduled_at: {DateTime.add(DateTime.utc_now(:second), 35 * 60), delta: 60}
      )

      expect_deauthorize("acct_RET")

      assert %{success: 1, failure: 0} =
               Oban.drain_queue(queue: :payments, with_scheduled: true)

      assert_received {:oauth_deauthorize, "acct_RET"}
    end

    test "schedules revocation for a legacy account too" do
      user = insert(:user)
      insert(:connect_account, user: user, provider_account_id: "acct_OLD")

      assert :ok = FinancialRetention.anonymise_host(user.id)

      assert_enqueued(worker: DeauthorizeConnectAccount, args: %{stripe_account_id: "acct_OLD"})
    end

    test "scrubs attendee PII, retains host PII, soft-deletes connect" do
      user = insert(:user, email: "host-financial-retention@example.com")
      insert(:connect_account, user: user, status: :active)

      bp =
        insert(:booking_payment,
          host_user_id: user.id,
          host_email: "host-financial-retention@example.com",
          host_name: "Host Person",
          attendee_email: "alice@example.com",
          attendee_name: "Alice",
          meeting_type_name: "Consult"
        )

      assert :ok = FinancialRetention.anonymise_host(user.id)

      bp = Repo.reload(bp)
      # host snapshot retained
      assert bp.host_email == "host-financial-retention@example.com"
      assert bp.host_name == "Host Person"
      assert bp.host_user_id == user.id
      # attendee PII scrubbed to nil
      assert is_nil(bp.attendee_email)
      assert is_nil(bp.attendee_name)
      assert bp.meeting_type_name == "[deleted]"
      assert %DateTime{} = bp.host_deleted_at

      # connect_account is soft-deleted and excluded from the live lookup
      refute ConnectAccountQueries.live_for_user(user.id)
    end

    test "is idempotent — re-running does not re-stamp already anonymised rows" do
      user = insert(:user)
      insert(:connect_account, user: user)

      bp = insert(:booking_payment, host_user_id: user.id)

      assert :ok = FinancialRetention.anonymise_host(user.id)

      # An earlier stamp than any a second run could write, so a re-stamp shows
      # even within the same second.
      assert %DateTime{} = Repo.reload(bp).host_deleted_at
      first_stamp = ~U[2026-01-01 00:00:00Z]
      bp |> Repo.reload() |> Changeset.change(host_deleted_at: first_stamp) |> Repo.update!()

      # Running again must not touch already-anonymised rows.
      assert :ok = FinancialRetention.anonymise_host(user.id)

      assert Repo.reload(bp).host_deleted_at == first_stamp
    end

    test "is a no-op when the user has no payment-related rows" do
      user = insert(:user)
      assert :ok = FinancialRetention.anonymise_host(user.id)
    end
  end

  describe "retention_cutoff/3" do
    test "is the start of the calendar year that began ten years ago, by default" do
      assert FinancialRetention.retention_cutoff(~D[2036-12-31]) == ~U[2026-01-01 00:00:00Z]
      assert FinancialRetention.retention_cutoff(~D[2037-01-01]) == ~U[2027-01-01 00:00:00Z]
      assert FinancialRetention.retention_cutoff(~D[2037-12-31]) == ~U[2027-01-01 00:00:00Z]
    end

    test "follows a financial year that starts mid-year" do
      # An April-to-March year, kept seven years: the year ending 31 March
      # 2027 closes seven years later on 31 March 2034.
      assert FinancialRetention.retention_cutoff(~D[2034-03-31], 7, 4) == ~U[2026-04-01 00:00:00Z]
      assert FinancialRetention.retention_cutoff(~D[2034-04-01], 7, 4) == ~U[2027-04-01 00:00:00Z]
    end

    test "handles a leap day" do
      assert FinancialRetention.retention_cutoff(~D[2036-02-29]) == ~U[2026-01-01 00:00:00Z]
    end
  end

  describe "purge_expired/1 for deleted hosts" do
    test "deletes a booking payment once the year it was paid in closed ten years ago" do
      expired = retained_booking_payment(paid_at: @end_of_2026)
      current = retained_booking_payment(paid_at: @start_of_2027)

      assert {:ok, %{booking_payments_deleted: 1}} =
               FinancialRetention.purge_expired(@first_day_purged)

      refute Repo.reload(expired)
      assert Repo.reload(current)
    end

    test "deletes a booking payment's refund records with it" do
      expired = retained_booking_payment(paid_at: @end_of_2026)
      refund = insert(:booking_payment_refund, booking_payment: expired, status: :succeeded)

      assert {:ok, %{booking_payments_deleted: 1}} =
               FinancialRetention.purge_expired(@first_day_purged)

      refute Repo.reload(refund)
    end

    test "counts from the end of the year, so January and December rows expire together" do
      january = retained_booking_payment(paid_at: ~U[2026-01-03 10:00:00Z])
      december = retained_booking_payment(paid_at: ~U[2026-12-30 10:00:00Z])

      assert {:ok, %{booking_payments_deleted: 0}} =
               FinancialRetention.purge_expired(@last_day_kept)

      assert Repo.reload(january)
      assert Repo.reload(december)

      assert {:ok, %{booking_payments_deleted: 2}} =
               FinancialRetention.purge_expired(@first_day_purged)

      refute Repo.reload(january)
      refute Repo.reload(december)
    end

    test "dates a never-paid booking payment by when it was created" do
      unpaid = retained_booking_payment(paid_at: nil, inserted_at: @end_of_2026)

      assert {:ok, _counts} = FinancialRetention.purge_expired(@first_day_purged)

      refute Repo.reload(unpaid)
    end
  end

  describe "purge_expired/1 for hosts who still exist" do
    test "scrubs the attendee from an expired booking payment but keeps the row" do
      user = insert(:user)

      expired =
        insert(:paid_booking_payment,
          host_user_id: user.id,
          host_email: "host-financial-retention@example.com",
          paid_at: @end_of_2026
        )

      current = insert(:paid_booking_payment, host_user_id: user.id, paid_at: @start_of_2027)

      assert {:ok, %{booking_payment_attendees_scrubbed: 1, booking_payments_deleted: 0}} =
               FinancialRetention.purge_expired(@first_day_purged)

      scrubbed = Repo.reload(expired)
      assert is_nil(scrubbed.attendee_email)
      assert is_nil(scrubbed.attendee_name)
      assert scrubbed.host_email == "host-financial-retention@example.com"
      assert scrubbed.amount_cents == expired.amount_cents

      untouched = Repo.reload(current)
      assert untouched.attendee_email == current.attendee_email
      assert untouched.attendee_name == current.attendee_name
    end
  end

  describe "the deployment's own providers" do
    test "anonymise_host/1 calls each with the user and the time, in Core's transaction" do
      with_scoped_config(:tymeslot,
        financial_retention_providers: [RecordingProvider, SecondProvider]
      )

      user = insert(:user)
      %{id: user_id} = user
      payment = insert(:booking_payment, host_user_id: user_id)
      refute Repo.in_transaction?()

      assert :ok = FinancialRetention.anonymise_host(user_id)

      assert_received {RecordingProvider, :anonymise_host, ^user_id, now, true}
      assert_received {SecondProvider, :anonymise_host, ^user_id, ^now, true}

      # The instant Core stamped its own records with.
      assert Repo.reload(payment).host_deleted_at == now
    end

    test "a provider that raises rolls Core's own anonymisation back" do
      with_scoped_config(:tymeslot, financial_retention_providers: [RaisingProvider])

      user = insert(:user)

      account =
        insert(:connect_account, user: user, oauth_connected_at: DateTime.utc_now(:second))

      payment =
        insert(:booking_payment, host_user_id: user.id, attendee_email: "alice@example.com")

      assert_raise RuntimeError, "provider failed", fn ->
        FinancialRetention.anonymise_host(user.id)
      end

      assert %{attendee_email: "alice@example.com", host_deleted_at: nil} = Repo.reload(payment)
      assert ConnectAccountQueries.live_for_user(user.id).id == account.id
      assert all_enqueued(worker: DeauthorizeConnectAccount) == []
    end

    test "purge_expired/1 passes each the cutoff, in Core's transaction, and merges the counts" do
      with_scoped_config(:tymeslot,
        financial_retention_providers: [RecordingProvider, SecondProvider]
      )

      retained_booking_payment(paid_at: @end_of_2026)

      assert {:ok, counts} = FinancialRetention.purge_expired(@first_day_purged)

      assert counts == %{
               booking_payments_deleted: 1,
               booking_payment_attendees_scrubbed: 0,
               ledger_rows_deleted: 3,
               receipts_deleted: 5
             }

      assert_received {RecordingProvider, :purge_before, @start_of_2027, true}
      assert_received {SecondProvider, :purge_before, @start_of_2027, true}
    end

    test "a provider that raises rolls Core's own purge back" do
      with_scoped_config(:tymeslot, financial_retention_providers: [RaisingProvider])
      expired = retained_booking_payment(paid_at: @end_of_2026)

      assert_raise RuntimeError, "provider failed", fn ->
        FinancialRetention.purge_expired(@first_day_purged)
      end

      assert Repo.reload(expired)
    end

    test "without any, purge_expired/1 counts Core's records only" do
      without_scoped_config(:tymeslot, :financial_retention_providers)
      retained_booking_payment(paid_at: @end_of_2026)

      assert FinancialRetention.purge_expired(@first_day_purged) ==
               {:ok, %{booking_payments_deleted: 1, booking_payment_attendees_scrubbed: 0}}
    end
  end

  # A booking payment as `anonymise_host/1` leaves it.
  defp retained_booking_payment(fields) do
    insert(
      :paid_booking_payment,
      [attendee_email: nil, attendee_name: nil, host_deleted_at: ~U[2030-05-01 00:00:00Z]] ++
        fields
    )
  end
end
