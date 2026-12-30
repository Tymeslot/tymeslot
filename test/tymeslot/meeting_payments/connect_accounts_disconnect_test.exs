defmodule Tymeslot.MeetingPayments.ConnectAccountsDisconnectTest do
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :database
  @moduletag :payments
  @moduletag :integration

  import Ecto.Query, only: [from: 2]
  import Tymeslot.StripeConnectTestHelpers

  alias Oban.Job
  alias Oban.Worker
  alias Tymeslot.MeetingPayments
  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.ConnectAccountQueries
  alias Tymeslot.MeetingPayments.ConnectAccountRetirement
  alias Tymeslot.MeetingPayments.Workers.DeauthorizeConnectAccount
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting
  alias Tymeslot.Meetings.SeatHolds
  alias Tymeslot.Repo
  alias Tymeslot.StripeFixtures
  alias Tymeslot.StripeStub
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Test.TelemetryCapture

  @connect_event [:tymeslot, :meeting_payments, :connect]

  describe "disconnect/1" do
    test "soft-deletes the live account" do
      user = insert(:user)
      {:ok, _placeholder} = ConnectAccountQueries.insert_placeholder(user.id)

      assert {:ok, %{cancelled_count: 0}} = ConnectAccountRetirement.disconnect(user)

      refute ConnectAccountQueries.live_for_user(user.id)
    end

    test "is a noop when no account exists" do
      user = insert(:user)
      assert {:ok, %{cancelled_count: 0}} = ConnectAccountRetirement.disconnect(user)
    end

    test "is reported as disconnected only when there was a Stripe account to remove" do
      user = insert(:user)
      insert(:connect_account, user: user, provider_account_id: "acct_TEL")
      ref = TelemetryCapture.attach([@connect_event])

      assert {:ok, _result} = ConnectAccountRetirement.disconnect(user)
      assert_received {@connect_event, ^ref, %{count: 1}, %{stage: :disconnected, reason: :none}}

      assert {:ok, _result} = ConnectAccountRetirement.disconnect(user)
      refute_received {@connect_event, ^ref, _measurements, _metadata}
    end

    test "report: false removes the account without counting a disconnect" do
      user = insert(:user)
      insert(:connect_account, user: user, provider_account_id: "acct_QUIET")
      ref = TelemetryCapture.attach([@connect_event])

      assert {:ok, _result} = MeetingPayments.disconnect(user, report: false)

      refute ConnectAccountQueries.live_for_user(user.id)
      refute_received {@connect_event, ^ref, _measurements, _metadata}
    end

    test "removing the placeholder of an onboarding that never finished is not reported" do
      user = insert(:user)
      {:ok, _placeholder} = ConnectAccountQueries.insert_placeholder(user.id)
      ref = TelemetryCapture.attach([@connect_event])

      assert {:ok, _result} = ConnectAccountRetirement.disconnect(user)

      refute ConnectAccountQueries.live_for_user(user.id)
      refute_received {@connect_event, ^ref, _measurements, _metadata}
    end

    test "does not overwrite a payment that was concurrently transitioned to paid" do
      # The host's open checkouts are listed and closed outside the transaction.
      # A checkout.session.completed webhook handled before it starts flips the
      # row to "paid", which the locked read inside it must leave out, so the
      # paid status is preserved and cancelled_count stays accurate.
      user = insert(:user)
      {:ok, _account} = ConnectAccountQueries.insert_placeholder(user.id)

      payment =
        insert(:booking_payment,
          host_user_id: user.id,
          provider_checkout_id: "cs_race_test",
          status: :pending
        )

      # The webhook arrives while the checkout, listed as pending, is closed.
      StripeStub.stub(:expire_checkout_session, fn _request ->
        {:ok, _updated} = BookingPaymentQueries.update(payment, %{status: :paid})
        {:error_fixture, "invalid_request_error"}
      end)

      StripeStub.stub(:retrieve_checkout_session, StripeFixtures.object("checkout_session_paid"))

      assert {:ok, %{cancelled_count: 0}} = ConnectAccountRetirement.disconnect(user)

      # The payment row must still be "paid" — not "failed".
      reloaded = BookingPaymentQueries.get(payment.id)
      assert reloaded.status == :paid
    end

    # Closing the checkouts takes a request each, long enough for another
    # attendee to be sent to pay.
    test "closes a checkout opened while the others are being closed" do
      user = insert(:user)
      insert(:connect_account, user: user, provider_account_id: "acct_BUSY")

      [first, late] =
        for name <- ["first", "late"] do
          insert(:booking_payment,
            host_user_id: user.id,
            meeting: insert(:meeting, status: :awaiting_payment, organizer_user_id: user.id),
            provider_account_id: "acct_BUSY",
            provider_checkout_id: if(name == "first", do: "cs_first")
          )
        end

      # The late one is paid by a debit at once, so it can no longer be expired.
      StripeStub.stub(:expire_checkout_session, fn
        %{path: "/v1/checkout/sessions/cs_first/expire"} ->
          {:ok, _opened} = BookingPaymentQueries.update(late, %{provider_checkout_id: "cs_late"})
          StripeFixtures.object("checkout_session_expired")

        %{path: "/v1/checkout/sessions/cs_late/expire"} ->
          {:error_fixture, "invalid_request_error"}
      end)

      StripeStub.expect(
        :retrieve_checkout_session,
        StripeFixtures.object("checkout_session_payment", %{
          "id" => "cs_late",
          "status" => "complete",
          "payment_status" => "unpaid"
        })
      )

      assert {:ok, %{cancelled_count: 2}} = ConnectAccountRetirement.disconnect(user)

      assert %{status: :failed, refund_on_arrival_since: nil} = Repo.reload!(first)
      assert %{status: :failed, refund_on_arrival_since: %DateTime{}} = Repo.reload!(late)
      assert {:ok, %{status: :expired}} = MeetingQueries.get_meeting(late.meeting_id)
    end

    # A row that no longer passes the full meeting validation (here a solo
    # meeting with no attendee name, as older rows can carry) must still
    # have its slot released.
    test "expires a pending booking's meeting whose other fields no longer pass validation" do
      user = insert(:user)
      {:ok, _account} = ConnectAccountQueries.insert_placeholder(user.id)
      meeting = insert(:meeting, status: :awaiting_payment, organizer_user_id: user.id)

      Repo.update_all(from(m in Meeting, where: m.id == ^meeting.id), set: [attendee_name: nil])

      insert(:booking_payment,
        host_user_id: user.id,
        meeting: meeting,
        provider_checkout_id: "cs_LEGACY",
        status: :pending
      )

      StripeStub.stub(:expire_checkout_session, StripeFixtures.object("checkout_session_expired"))

      assert {:ok, %{cancelled_count: 1}} = ConnectAccountRetirement.disconnect(user)
      assert {:ok, %{status: :expired}} = MeetingQueries.get_meeting(meeting.id)
    end

    # A group session others have booked keeps going ahead: the pending
    # seat's hold is released as failed, and its booker told, but the
    # meeting is never expired as a one-to-one booking's would be.
    test "releases an open seat hold without expiring its group meeting" do
      user = insert(:user)
      {:ok, _account} = ConnectAccountQueries.insert_placeholder(user.id)
      meeting = insert(:group_meeting, organizer_user: user, status: :confirmed, capacity: 4)
      insert(:participant, meeting: meeting)
      hold = insert(:seat_hold, meeting: meeting)
      Phoenix.PubSub.subscribe(Tymeslot.PubSub, SeatHolds.topic(hold.id))

      payment =
        insert(:booking_payment,
          host_user_id: user.id,
          meeting: meeting,
          seat_hold_id: hold.id,
          seat_payment: true,
          provider_checkout_id: "cs_SEAT_OPEN",
          status: :pending
        )

      StripeStub.stub(:expire_checkout_session, StripeFixtures.object("checkout_session_expired"))

      assert {:ok, %{cancelled_count: 1}} = ConnectAccountRetirement.disconnect(user)

      assert BookingPaymentQueries.get(payment.id).status == :failed
      assert %{status: :released, released_reason: :failed} = SeatHolds.get(hold.id)
      assert {:ok, %{status: :confirmed}} = MeetingQueries.get_meeting(meeting.id)
      assert_receive :expired
    end

    # Disconnecting neither settles nor cancels a refund the host already owes;
    # it only takes away their ability to issue it from Tymeslot. The count is
    # reported so the caller can say so, rather than let the obligation drop
    # off the screen along with the account.
    test "reports the refunds the host is still holding" do
      user = insert(:user)
      {:ok, _account} = ConnectAccountQueries.insert_placeholder(user.id)

      meeting = insert(:meeting, status: :cancelled, cancelled_at: DateTime.utc_now(:second))
      payment = insert(:paid_booking_payment, host_user_id: user.id, meeting: meeting)

      assert {:ok, %{outstanding_refunds_count: 1}} = ConnectAccountRetirement.disconnect(user)

      # Untouched: still owed, still unrefunded, just no longer refundable here.
      reloaded = BookingPaymentQueries.get(payment.id)
      assert reloaded.status == :paid
      assert reloaded.refunded_amount_cents == 0
    end

    test "reports no outstanding refunds when the host owes nothing" do
      user = insert(:user)
      {:ok, _account} = ConnectAccountQueries.insert_placeholder(user.id)

      insert(:paid_booking_payment,
        host_user_id: user.id,
        meeting: insert(:meeting, status: :confirmed)
      )

      assert {:ok, %{outstanding_refunds_count: 0}} = ConnectAccountRetirement.disconnect(user)
    end
  end

  describe "disconnect/1 revoking access" do
    setup :enable_meeting_payments

    test "disconnecting an OAuth account schedules revocation after checkouts can have ended" do
      user = insert(:user)

      insert(:connect_account,
        user: user,
        provider_account_id: "acct_OA",
        oauth_connected_at: DateTime.utc_now(:second)
      )

      assert {:ok, _result} = ConnectAccountRetirement.disconnect(user)

      assert_enqueued(
        worker: DeauthorizeConnectAccount,
        args: %{stripe_account_id: "acct_OA"},
        scheduled_at: {DateTime.add(DateTime.utc_now(:second), 35 * 60), delta: 60}
      )
    end

    test "disconnecting a legacy account schedules its revocation too" do
      user = insert(:user)
      insert(:connect_account, user: user, provider_account_id: "acct_LEG")

      assert {:ok, _result} = ConnectAccountRetirement.disconnect(user)

      refute ConnectAccountQueries.live_for_user(user.id)

      assert_enqueued(
        worker: DeauthorizeConnectAccount,
        args: %{stripe_account_id: "acct_LEG"},
        scheduled_at: {DateTime.add(DateTime.utc_now(:second), 35 * 60), delta: 60}
      )
    end

    # An account removed with no revocation scheduled would leave Tymeslot
    # holding access the host believes is gone.
    test "an account whose revocation cannot be scheduled stays connected" do
      user = insert(:user)
      insert(:connect_account, user: user, provider_account_id: "acct_KEPT")
      meeting = insert(:meeting, status: :awaiting_payment, organizer_user_id: user.id)
      payment = insert(:booking_payment, host_user_id: user.id, meeting: meeting)
      ref = TelemetryCapture.attach([@connect_event])

      JobRefusal.with_refused_inserts(
        JobRefusal.worker(DeauthorizeConnectAccount),
        :queue_not_available,
        fn ->
          assert {:error, {:revocation_not_scheduled, :queue_not_available}} =
                   ConnectAccountRetirement.disconnect(user)
        end
      )

      assert ConnectAccountQueries.live_for_user(user.id).provider_account_id == "acct_KEPT"
      assert BookingPaymentQueries.get(payment.id).status == :pending
      assert {:ok, %{status: :awaiting_payment}} = MeetingQueries.get_meeting(meeting.id)
      refute_received {@connect_event, ^ref, _measurements, _metadata}

      assert {:ok, %{cancelled_count: 1}} = ConnectAccountRetirement.disconnect(user)
      refute ConnectAccountQueries.live_for_user(user.id)
      assert_enqueued(worker: DeauthorizeConnectAccount, args: %{stripe_account_id: "acct_KEPT"})
    end

    test "reconnecting the same account before revocation keeps it" do
      user = insert(:user)
      connect_account(user, "acct_DROPPED")
      assert {:ok, _result} = ConnectAccountRetirement.disconnect(user)

      connect_account(user, "acct_DROPPED")

      # No deauthorisation stub: the job fails on any OAuth request.
      assert %{success: 1, failure: 0} =
               Oban.drain_queue(queue: :payments, with_scheduled: true)

      assert ConnectAccountQueries.live_for_user(user.id).provider_account_id == "acct_DROPPED"
    end

    test "a later disconnect pushes back a revocation still pending" do
      user = insert(:user)
      connect_account(user, "acct_DROPPED")
      assert {:ok, _result} = ConnectAccountRetirement.disconnect(user)

      # The first job is now older than the worker's own 60-second window.
      long_ago = DateTime.add(DateTime.utc_now(:second), -600)

      Repo.update_all(
        from(j in Job, where: j.worker == ^Worker.to_string(DeauthorizeConnectAccount)),
        set: [inserted_at: long_ago, scheduled_at: DateTime.add(long_ago, 120)]
      )

      connect_account(user, "acct_DROPPED")
      assert {:ok, _result} = ConnectAccountRetirement.disconnect(user)

      assert [job] = all_enqueued(worker: DeauthorizeConnectAccount)
      assert job.args == %{"stripe_account_id" => "acct_DROPPED"}

      assert_in_delta DateTime.diff(job.scheduled_at, DateTime.utc_now(:second)),
                      35 * 60,
                      60
    end

    test "an OAuth account is revoked once the delay has passed" do
      user = insert(:user)
      connect_account(user, "acct_DROPPED")
      assert {:ok, _result} = ConnectAccountRetirement.disconnect(user)

      expect_deauthorize("acct_DROPPED")

      assert %{success: 1, failure: 0} =
               Oban.drain_queue(queue: :payments, with_scheduled: true)

      assert_received {:oauth_deauthorize, "acct_DROPPED"}
    end
  end
end
