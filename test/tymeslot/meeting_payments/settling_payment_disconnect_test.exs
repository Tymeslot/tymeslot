defmodule Tymeslot.MeetingPayments.SettlingPaymentDisconnectTest do
  @moduledoc """
  A bank debit still settling when its host's Stripe account leaves Tymeslot:
  the attendee finished the checkout, and the money arrives days later, or
  never. The booking is released, and the money is refunded in full if it
  arrives, never booked, so Tymeslot keeps its access to the account until
  then.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :payments
  @moduletag :integration

  import Ecto.Query, only: [from: 2]
  import Tymeslot.AdminAlertsCaptureHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.StripeConnectTestHelpers

  alias Ecto.Changeset
  alias Oban.Job
  alias Oban.Worker
  alias Tymeslot.Auth.AccountDeletion
  alias Tymeslot.FinancialRetention
  alias Tymeslot.MeetingPayments
  alias Tymeslot.MeetingPayments.BookingPayments
  alias Tymeslot.MeetingPayments.CheckoutReconciliation
  alias Tymeslot.MeetingPayments.ConnectAccountQueries
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.AccountDeauthorized
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionAsyncPaymentFailed
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionCompleted
  alias Tymeslot.MeetingPayments.RefundSchema
  alias Tymeslot.MeetingPayments.Workers.DeauthorizeConnectAccount
  alias Tymeslot.MeetingPayments.Workers.ExecuteRefund
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.SeatHolds
  alias Tymeslot.StripeFixtures
  alias Tymeslot.StripeStub
  alias Tymeslot.StripeStubResponses
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.SendBookingPaymentRefunded
  alias Tymeslot.Workers.SendSettlingPaymentsCutOff

  @account "acct_SETTLING"
  @checkout "cs_SETTLING"

  setup :capture_scoped_admin_alerts

  setup do
    host = insert(:user)
    insert(:profile, user: host)

    account =
      insert(:connect_account,
        user: host,
        provider_account_id: @account,
        charges_enabled: true,
        oauth_connected_at: ~U[2026-11-01 10:00:00Z]
      )

    meeting =
      insert(:meeting,
        status: :awaiting_payment,
        organizer_user_id: host.id,
        organizer_email: host.email
      )

    payment = insert_payment(host, meeting: meeting)

    %{host: host, account: account, meeting: meeting, payment: payment}
  end

  defp insert_payment(host, attrs) do
    insert(
      :booking_payment,
      Keyword.merge(
        [
          host_user_id: host.id,
          host_email: host.email,
          host_name: "Grace Host",
          attendee_name: "Ada Lovelace",
          attendee_email: "ada@example.com",
          meeting_type_name: "Mentoring",
          provider_account_id: @account,
          provider_checkout_id: @checkout
        ],
        attrs
      )
    )
  end

  defp event(type, id, payment_status) do
    %{
      "id" => id,
      "account" => @account,
      "type" => type,
      "created" => System.os_time(:second),
      "data" => %{
        "object" => %{
          "id" => @checkout,
          "payment_intent" => "pi_SETTLING",
          "status" => "complete",
          "payment_status" => payment_status,
          "amount_total" => 5000,
          "currency" => "eur"
        }
      }
    }
  end

  defp finish_checkout,
    do:
      CheckoutSessionCompleted.handle(
        event("checkout.session.completed", "evt_FINISHED", "unpaid")
      )

  defp money_arrives(id \\ "evt_ARRIVED"),
    do:
      CheckoutSessionCompleted.handle(
        event("checkout.session.async_payment_succeeded", id, "paid")
      )

  defp money_fails,
    do:
      CheckoutSessionAsyncPaymentFailed.handle(
        event("checkout.session.async_payment_failed", "evt_BOUNCED", "unpaid")
      )

  # Stripe will not expire a finished checkout; read back, it is complete
  # with `payment_status`.
  defp stub_finished_checkout(payment_status \\ "unpaid") do
    StripeStub.stub(:expire_checkout_session, {:error_fixture, "invalid_request_error"})

    StripeStub.stub(
      :retrieve_checkout_session,
      StripeFixtures.object("checkout_session_payment", %{
        "id" => @checkout,
        "status" => "complete",
        "payment_status" => payment_status,
        "amount_total" => 5000,
        "currency" => "eur",
        "payment_intent" => "pi_SETTLING"
      })
    )
  end

  defp stub_refund do
    StripeStub.stub(
      :retrieve_payment_intent,
      StripeFixtures.object("payment_intent_with_latest_charge", %{
        "latest_charge" => %{"id" => "ch_SETTLING"}
      })
    )

    StripeStub.stub(:create_refund, &StripeStubResponses.refund(&1, "re_SETTLING"))
  end

  defp disconnect_while_settling(host) do
    assert :ok = finish_checkout()
    stub_finished_checkout()
    assert {:ok, %{cancelled_count: 1}} = MeetingPayments.disconnect(host)
  end

  defp revoke, do: perform_job(DeauthorizeConnectAccount, %{"stripe_account_id" => @account})

  defp refunds(payment),
    do: Repo.all(from(r in RefundSchema, where: r.booking_payment_id == ^payment.id))

  defp run_refunds do
    for job <- all_enqueued(worker: ExecuteRefund), do: perform_job(ExecuteRefund, job.args)
  end

  defp disconnected_days_ago(payment, days) do
    payment
    |> Repo.reload!()
    |> Changeset.change(
      refund_on_arrival_since: DateTime.add(DateTime.utc_now(:second), -days, :day)
    )
    |> Repo.update!()
  end

  defp assert_refunded_not_booked(%{meeting: meeting, payment: payment}) do
    assert {:ok, %{status: :expired}} = MeetingQueries.get_meeting(meeting.id)
    refute_enqueued(worker: CalendarEventWorker)

    assert [%{source: :late_payment, amount_cents: 5000, status: :succeeded}] = refunds(payment)

    assert %{status: :refunded, refunded_amount_cents: 5000} = Repo.reload!(payment)
  end

  describe "a host disconnecting" do
    # The slot is free and the meeting weeks away, so nothing but the
    # disconnect stops the booking being reinstated.
    test "keeps access until the money arrives, refunds it in full, then revokes", context do
      disconnect_while_settling(context.host)

      assert Repo.reload!(context.payment).status == :failed
      assert {:ok, %{status: :expired}} = MeetingQueries.get_meeting(context.meeting.id)

      # No deauthorisation stub: asking Stripe to revoke would fail the job.
      assert {:snooze, seconds} = revoke()
      assert seconds in 60..86_400

      stub_refund()
      assert :ok = money_arrives()

      # Recorded and not made yet, the refund still needs the access.
      assert [%{status: :pending}] = refunds(context.payment)
      assert {:snooze, _seconds} = revoke()

      run_refunds()
      assert_refunded_not_booked(context)

      assert [%{form: %{"amount" => "5000"}, headers: %{"stripe-account" => @account}}] =
               StripeStub.requests(:create_refund)

      assert [email_job] = all_enqueued(worker: SendBookingPaymentRefunded)
      assert :ok = SendBookingPaymentRefunded.perform(%{email_job | attempt: 1})

      assert_received {:email, %{to: [{"Ada Lovelace", "ada@example.com"}]}}

      expect_deauthorize(@account)
      assert :ok = revoke()
      assert_received {:oauth_deauthorize, @account}
      refute_received {:send_alert, _type, _payload}
    end

    test "a debit that fails lets the revocation go ahead", context do
      disconnect_while_settling(context.host)
      assert {:snooze, _seconds} = revoke()

      assert :ok = money_fails()

      # Delivered late, the news that the checkout was finished changes nothing.
      assert :ok = finish_checkout()

      expect_deauthorize(@account)
      assert :ok = revoke()
      assert refunds(context.payment) == []
      refute_received {:send_alert, _type, _payload}
    end

    test "a success delivered twice, and after it the finish, refunds once", context do
      disconnect_while_settling(context.host)
      stub_refund()

      assert :ok = money_arrives()
      assert :ok = money_arrives()
      assert :ok = money_arrives("reconcile:#{@checkout}")
      assert :ok = finish_checkout()
      run_refunds()
      assert :ok = money_arrives("evt_AGAIN")

      assert_refunded_not_booked(context)
    end

    # The finished checkout's event was never delivered, so only Stripe,
    # asked during the disconnect, knows the money is on its way.
    test "finds a payment settling that no event reported", context do
      stub_finished_checkout()
      assert {:ok, %{cancelled_count: 1}} = MeetingPayments.disconnect(context.host)

      assert {:snooze, _seconds} = revoke()
    end

    # Stripe answers nothing during the disconnect, but the event said so.
    test "trusts the event when Stripe cannot be asked", context do
      assert :ok = finish_checkout()
      StripeStub.stub(:expire_checkout_session, {:error_fixture, "invalid_request_error"})
      StripeStub.stub(:retrieve_checkout_session, {:error_fixture, "invalid_request_error"})

      assert {:ok, %{cancelled_count: 1}} = MeetingPayments.disconnect(context.host)
      StripeStub.stub(:retrieve_checkout_session, {:error_fixture, "invalid_request_error"})
      assert {:snooze, _seconds} = revoke()
    end

    # Expiring failed while the attendee could still pay, and they then
    # chose a debit.
    test "waits for a debit chosen after the disconnect", context do
      StripeStub.stub(:expire_checkout_session, {:error_fixture, "invalid_request_error"})

      StripeStub.stub(
        :retrieve_checkout_session,
        StripeFixtures.object("checkout_session_payment", %{"id" => @checkout})
      )

      assert {:ok, %{cancelled_count: 1}} = MeetingPayments.disconnect(context.host)
      assert :ok = finish_checkout()
      stub_finished_checkout()

      assert {:snooze, _seconds} = revoke()

      stub_refund()
      assert :ok = money_arrives()
      run_refunds()
      assert_refunded_not_booked(context)
    end

    test "is settled by the waiting revocation when Stripe's event is lost", context do
      disconnect_while_settling(context.host)
      stub_finished_checkout("paid")
      stub_refund()

      assert {:snooze, _seconds} = revoke()
      run_refunds()
      assert_refunded_not_booked(context)

      expect_deauthorize(@account)
      assert :ok = revoke()
    end

    test "still refunds, never books, once the host has reconnected", context do
      disconnect_while_settling(context.host)

      insert(:connect_account,
        user: context.host,
        provider_account_id: @account,
        charges_enabled: true
      )

      # Connected again, the account is left alone.
      assert :ok = revoke()

      stub_refund()
      assert :ok = money_arrives()
      run_refunds()
      assert_refunded_not_booked(context)
    end

    test "a second disconnect waits for the first one's payment", context do
      disconnect_while_settling(context.host)

      insert(:connect_account,
        user: context.host,
        provider_account_id: @account,
        charges_enabled: true
      )

      assert {:ok, %{cancelled_count: 0}} = MeetingPayments.disconnect(context.host)
      assert {:snooze, _seconds} = revoke()
    end

    test "refunds a payment whose booking could not be released", context do
      disconnect_while_settling(context.host)

      context.meeting
      |> Repo.reload!()
      |> Changeset.change(status: :awaiting_payment)
      |> Repo.update!()

      stub_refund()
      assert :ok = money_arrives()
      run_refunds()
      assert_refunded_not_booked(context)
    end

    test "gives up after two weeks, revokes and alerts an admin", context do
      disconnect_while_settling(context.host)
      disconnected_days_ago(context.payment, 15)

      expect_deauthorize(@account)
      assert :ok = revoke()

      assert_received {:send_alert, :connect_revoked_while_settling, alert}
      assert alert.stripe_account_id == @account
      assert alert.booking_payment_ids == [context.payment.id]
    end

    @tag :capture_log
    test "raises that alert only once Stripe has revoked the access", context do
      disconnect_while_settling(context.host)
      disconnected_days_ago(context.payment, 15)

      expect_deauthorize(@account, {:error, :oauth_failed})
      assert {:error, :oauth_failed} = revoke()
      refute_received {:send_alert, _type, _payload}
    end

    test "keeps a connection the host makes while Stripe is asked about the payment", context do
      disconnect_while_settling(context.host)
      disconnected_days_ago(context.payment, 15)

      StripeStub.stub(:retrieve_checkout_session, fn _request ->
        insert(:connect_account, user: context.host, provider_account_id: @account)
        {:error_fixture, "invalid_request_error"}
      end)

      expect_deauthorize(@account, :ok, times: 0)
      assert :ok = revoke()
      refute_received {:send_alert, _type, _payload}
    end

    # Rows disconnected before settling payments were recorded.
    test "does not wait for a failed payment nobody reported settling", context do
      context.payment |> Changeset.change(status: :failed) |> Repo.update!()
      ConnectAccountQueries.soft_delete_for_user(context.host.id, DateTime.utc_now(:second))

      expect_deauthorize(@account)
      assert :ok = revoke()
    end

    test "waiting does not use up the revocation's attempts", context do
      disconnect_while_settling(context.host)

      assert %{snoozed: 1} = Oban.drain_queue(queue: :payments, with_scheduled: true)

      worker = Worker.to_string(DeauthorizeConnectAccount)
      assert %{attempt: 0} = Repo.one!(from(j in Job, where: j.worker == ^worker))
    end
  end

  describe "a paid series and a held seat" do
    test "a series' payment is refunded whole and no session comes back", context do
      series = insert(:booking_series, organizer_user: context.host)

      sessions =
        for week <- 1..2 do
          start = DateTime.add(DateTime.utc_now(:second), week * 7, :day)

          insert(:meeting,
            status: :awaiting_payment,
            organizer_user_id: context.host.id,
            series_id: series.id,
            start_time: start,
            end_time: DateTime.add(start, 1, :hour)
          )
        end

      Repo.delete!(context.payment)
      payment = insert_payment(context.host, meeting: nil, series_id: series.id)

      disconnect_while_settling(context.host)
      stub_refund()
      assert :ok = money_arrives()
      run_refunds()

      assert Enum.map(sessions, &Repo.reload!(&1).status) == [:expired, :expired]
      assert [%{source: :late_payment, amount_cents: 5000}] = refunds(payment)
    end

    test "a seat's payment is refunded and books no seat", context do
      session =
        insert(:group_meeting, organizer_user: context.host, status: :confirmed, capacity: 4)

      insert(:participant, meeting: session)
      hold = insert(:seat_hold, meeting: session)
      Repo.delete!(context.payment)

      payment =
        insert_payment(context.host, meeting: session, seat_hold_id: hold.id, seat_payment: true)

      disconnect_while_settling(context.host)
      stub_refund()
      assert :ok = money_arrives()
      run_refunds()

      assert %{status: :released} = SeatHolds.get(hold.id)
      assert %{status: :refunded, participant_id: nil} = Repo.reload!(payment)
      assert {:ok, %{status: :confirmed}} = MeetingQueries.get_meeting(session.id)
    end
  end

  describe "a host deleting their account" do
    test "keeps access past the deletion until the money has gone back", context do
      with_scoped_config(:tymeslot, account_deletion_grace_days: 14, account_deletion_hook: nil)
      assert :ok = finish_checkout()
      stub_finished_checkout()

      assert {:ok, _pending} =
               AccountDeletion.request_account_deletion(
                 context.host,
                 %{"current_password" => "Password123!"},
                 ip: "203.0.113.9",
                 user_agent: "ExUnit"
               )

      assert %{success: 1} = Oban.drain_queue(queue: :payments)
      assert %{status: :failed} = Repo.reload!(context.payment)

      # The deletion itself disconnects an account with nothing pending left.
      assert {:ok, %{cancelled_count: 0}} =
               MeetingPayments.disconnect(context.host, report: false)

      assert {:snooze, _seconds} = revoke()

      stub_refund()
      assert :ok = money_arrives()
      run_refunds()
      assert_refunded_not_booked(context)
    end

    # The disconnect that goes with a deletion is best effort, so the
    # retention step may be what removes the account.
    test "marks what is settling when only the retention step removes the account", context do
      assert :ok = finish_checkout()
      stub_finished_checkout()

      assert :ok = FinancialRetention.anonymise_host(context.host.id)

      assert {:snooze, _seconds} = revoke()
    end
  end

  describe "a host removing Tymeslot at Stripe" do
    defp deauthorized do
      %{
        "id" => "evt_DEAUTH",
        "type" => "account.application.deauthorized",
        "created" => System.os_time(:second),
        "account" => @account,
        "data" => %{"object" => %{"id" => "ca_PLATFORM", "object" => "application"}}
      }
    end

    test "is told which payments were in flight, once", context do
      assert :ok = finish_checkout()

      assert :ok = AccountDeauthorized.handle(deauthorized())
      assert :ok = AccountDeauthorized.handle(deauthorized())

      refute ConnectAccountQueries.live_for_user(context.host.id)
      assert [job] = all_enqueued(worker: SendSettlingPaymentsCutOff)
      assert :ok = perform_job(SendSettlingPaymentsCutOff, job.args)

      assert_received {:email, email}
      assert email.to == [{"Grace Host", context.host.email}]
      assert email.text_body =~ "Ada Lovelace"
      assert email.text_body =~ "€50.00"
      assert email.text_body =~ "Mentoring"
      assert email.html_body =~ "Ada Lovelace"
    end

    # Stripe sends the event again, so the host is told by a later delivery.
    test "keeps the account until the email about its payments can be queued", context do
      assert :ok = finish_checkout()

      JobRefusal.with_refused_inserts(
        JobRefusal.worker(SendSettlingPaymentsCutOff),
        :queue_not_available,
        fn ->
          assert {:error, :retry_later, {:cut_off_email_not_queued, :queue_not_available}} =
                   AccountDeauthorized.handle(deauthorized())
        end
      )

      assert ConnectAccountQueries.live_for_user(context.host.id)
      assert Repo.reload!(context.payment).status == :pending

      assert :ok = AccountDeauthorized.handle(deauthorized())
      refute ConnectAccountQueries.live_for_user(context.host.id)
      assert [_job] = all_enqueued(worker: SendSettlingPaymentsCutOff)
    end

    # With the account disconnected here already, the pending revocation is
    # what the event would drop.
    test "keeps an earlier disconnect's revocation until that email can be queued", context do
      disconnect_while_settling(context.host)

      JobRefusal.with_refused_inserts(
        JobRefusal.worker(SendSettlingPaymentsCutOff),
        :queue_not_available,
        fn ->
          assert {:error, :retry_later, {:cut_off_email_not_queued, :queue_not_available}} =
                   AccountDeauthorized.handle(deauthorized())
        end
      )

      assert [_waiting] = all_enqueued(worker: DeauthorizeConnectAccount)
    end

    test "is told of the payments an earlier disconnect was waiting for", context do
      disconnect_while_settling(context.host)

      assert :ok = AccountDeauthorized.handle(deauthorized())

      assert [%{args: %{"booking_payment_ids" => [id]}}] =
               all_enqueued(worker: SendSettlingPaymentsCutOff)

      assert id == context.payment.id
    end

    test "ends the wait an earlier disconnect left, with no alert two weeks on", context do
      disconnect_while_settling(context.host)
      assert [_waiting] = all_enqueued(worker: DeauthorizeConnectAccount)

      assert :ok = AccountDeauthorized.handle(deauthorized())

      refute_enqueued(worker: DeauthorizeConnectAccount)
    end

    test "ends that wait when the account had been connected again too", context do
      disconnect_while_settling(context.host)
      insert(:connect_account, user: context.host, provider_account_id: @account)

      assert :ok = AccountDeauthorized.handle(deauthorized())

      refute ConnectAccountQueries.live_for_user(context.host.id)
      refute_enqueued(worker: DeauthorizeConnectAccount)
      assert [_job] = all_enqueued(worker: SendSettlingPaymentsCutOff)
    end

    # Removed at Stripe, then connected and disconnected again here before the
    # event arrived: the access it reports gone has been given back since.
    test "from before the last connection ends nothing and tells nobody", context do
      disconnect_while_settling(context.host)
      before_connecting = DateTime.to_unix(~U[2026-10-31 10:00:00Z])

      assert :ok = AccountDeauthorized.handle(%{deauthorized() | "created" => before_connecting})

      assert [_waiting] = all_enqueued(worker: DeauthorizeConnectAccount)
      refute_enqueued(worker: SendSettlingPaymentsCutOff)
    end

    # An account one host disconnected and another connected.
    test "never reads of another host's attendees on the same account", context do
      disconnect_while_settling(context.host)
      other = insert(:user)

      theirs =
        insert_payment(other,
          meeting: nil,
          provider_checkout_id: "cs_OTHER",
          status: :failed,
          settling_since: DateTime.utc_now(:second),
          refund_on_arrival_since: DateTime.utc_now(:second)
        )

      assert :ok = AccountDeauthorized.handle(deauthorized())

      assert [worker: SendSettlingPaymentsCutOff]
             |> all_enqueued()
             |> Enum.map(& &1.args["booking_payment_ids"])
             |> Enum.sort() == Enum.sort([[context.payment.id], [theirs.id]])
    end

    test "is not written to when nothing was in flight" do
      assert :ok = AccountDeauthorized.handle(deauthorized())
      refute_enqueued(worker: SendSettlingPaymentsCutOff)
    end
  end

  describe "a checkout still settling" do
    test "is counted for the disconnect dialog until it settles", context do
      assert BookingPayments.count_settling_payments_for_host(context.host.id) == 0
      assert :ok = finish_checkout()
      assert BookingPayments.count_settling_payments_for_host(context.host.id) == 1

      assert :ok = money_fails()
      assert BookingPayments.count_settling_payments_for_host(context.host.id) == 0
    end

    test "is noted by the reconciler when its event never came", context do
      stub_finished_checkout()

      assert :skipped = CheckoutReconciliation.reconcile(context.payment)
      assert BookingPayments.count_settling_payments_for_host(context.host.id) == 1
      assert Repo.reload!(context.payment).status == :pending
    end

    # Nobody left: the ordinary late payment is booked as ever.
    test "books the meeting when the account stayed connected", context do
      assert :ok = finish_checkout()

      StripeStub.stub(
        :retrieve_payment_intent,
        StripeFixtures.object("payment_intent_with_latest_charge")
      )

      assert :ok = money_arrives()
      assert {:ok, %{status: :confirmed}} = MeetingQueries.get_meeting(context.meeting.id)
      assert refunds(context.payment) == []
    end
  end
end
