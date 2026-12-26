defmodule Tymeslot.Meetings.CancellationTest do
  @moduledoc """
  Cancelling a paid meeting with a refund, from the point of view of who asks.

  A refund moves the host's money, so only the host who took the payment may
  ask for one, and only the meeting's organiser may cancel it through here at
  all: its attendee, signed in under the booking address, is refused outright.
  A refusal must come before the meeting is touched: cancelling first and then
  failing would report a refund problem for a refund nobody was entitled to
  request.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :meetings
  @moduletag :payments
  @moduletag :integration

  import Mox
  import Tymeslot.MeetingTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.RefundQueries
  alias Tymeslot.MeetingPayments.Workers.ExecuteRefund
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Repo
  alias Tymeslot.StripeStub
  alias Tymeslot.StripeStubResponses
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.SendBookingPaymentRefunded

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()

    %{user: host} = create_user_with_profile()
    %{user: attendee} = create_user_with_profile()

    meeting =
      insert_meeting_for_user(host, %{attendee_email: attendee.email, start_offset: 3 * 86_400})

    payment =
      insert(:paid_booking_payment,
        meeting_id: meeting.id,
        host_user_id: host.id,
        host_email: host.email,
        provider_account_id: "acct_CANCELLATION"
      )

    {:ok, host: host, attendee: attendee, meeting: meeting, payment: payment}
  end

  describe "cancel_meeting_with_refund/3 by the host who took the payment" do
    test "cancels the meeting and refunds the requested amount", %{
      host: host,
      meeting: meeting,
      payment: payment
    } do
      StripeStub.expect(:create_refund, 1, fn request ->
        assert request.form["charge"] == payment.provider_charge_id
        assert request.form["amount"] == "2000"
        StripeStubResponses.refund(request, "re_host_cancel")
      end)

      assert {:ok, cancelled} =
               Meetings.cancel_meeting_with_refund(meeting, host.id, {:refund, 2000})

      assert cancelled.status == :cancelled

      reloaded = BookingPaymentQueries.get(payment.id)
      assert reloaded.refunded_amount_cents == 2000
      assert reloaded.status == :partially_refunded

      assert_enqueued(worker: SendBookingPaymentRefunded, args: %{booking_payment_id: payment.id})
    end
  end

  # Whatever stops the server once the meeting is cancelled, its refund is on
  # record with a job to make it.
  describe "cancel_meeting_with_refund/3 recording the refund with the cancellation" do
    test "the refund and its job are committed before Stripe is asked", %{
      host: host,
      meeting: meeting,
      payment: payment
    } do
      test_pid = self()

      StripeStub.expect(:create_refund, 1, fn request ->
        {:ok, %{status: status}} = MeetingQueries.get_meeting(meeting.id)
        refunds = RefundQueries.list_for_payment(payment.id)
        jobs = all_enqueued(worker: ExecuteRefund)
        send(test_pid, {:asked, status, refunds, jobs, Repo.in_transaction?()})
        StripeStubResponses.refund(request, "re_recorded")
      end)

      assert {:ok, _cancelled} =
               Meetings.cancel_meeting_with_refund(meeting, host.id, {:refund, 2000})

      assert_received {:asked, :cancelled, [refund], [job], false}
      assert %{amount_cents: 2000, status: :pending, requested_by_user_id: asked_by} = refund
      assert asked_by == host.id

      # Left to the attempt made here before the job makes its own.
      assert DateTime.compare(job.scheduled_at, DateTime.add(DateTime.utc_now(), 60)) == :gt

      assert [%{status: :succeeded}] = RefundQueries.list_for_payment(payment.id)
      assert [_job] = all_enqueued(worker: ExecuteRefund)
    end

    test "a refund that cannot be recorded cancels nothing", %{
      host: host,
      meeting: meeting,
      payment: payment
    } do
      JobRefusal.refuse_inserts(JobRefusal.worker(ExecuteRefund))

      assert catch_error(Meetings.cancel_meeting_with_refund(meeting, host.id, {:refund, 2000}))

      assert {:ok, %{status: :confirmed}} = MeetingQueries.get_meeting(meeting.id)
      assert RefundQueries.list_for_payment(payment.id) == []
      refute_enqueued(worker: EmailWorker)
    end

    test "a refund the payment does not allow leaves the meeting cancelled", %{
      host: host,
      meeting: meeting,
      payment: payment
    } do
      assert {:error, {:refund_failed, :invalid_amount}} =
               Meetings.cancel_meeting_with_refund(meeting, host.id, {:refund, 5001})

      assert {:ok, %{status: :cancelled}} = MeetingQueries.get_meeting(meeting.id)
      assert RefundQueries.list_for_payment(payment.id) == []
      assert_enqueued(worker: EmailWorker, args: %{action: "send_cancellation_emails"})
    end
  end

  # A request still awaiting approval is withdrawn, whose release refunds it.
  describe "cancel_meeting_with_refund/3 on a request awaiting approval" do
    defp held(meeting, attrs \\ []) do
      now = DateTime.utc_now(:second)

      defaults = [
        status: :awaiting_approval,
        approval_requested_at: now,
        approval_deadline_at: DateTime.add(now, 24, :hour)
      ]

      meeting |> Changeset.change(Keyword.merge(defaults, attrs)) |> Repo.update!()
    end

    test "is refunded once, whole, by its release", %{
      host: host,
      meeting: meeting,
      payment: payment
    } do
      assert {:ok, %{status: :cancelled}, :refund_pending} =
               Meetings.cancel_meeting_with_refund(held(meeting), host.id, {:refund, 2000})

      assert [%{amount_cents: 5000, source: :approval_release, status: :pending}] =
               RefundQueries.list_for_payment(payment.id)

      assert [_job] = all_enqueued(worker: ExecuteRefund)
    end

    test "stays held when the refund the host chose cannot be recorded", %{
      host: host,
      meeting: meeting,
      payment: payment
    } do
      JobRefusal.refuse_inserts(JobRefusal.worker(ExecuteRefund))
      regated = held(meeting, first_announced_at: DateTime.utc_now(:second))

      assert catch_error(Meetings.cancel_meeting_with_refund(regated, host.id, {:refund, 2000}))

      assert {:ok, %{status: :awaiting_approval}} = MeetingQueries.get_meeting(meeting.id)
      assert RefundQueries.list_for_payment(payment.id) == []
      refute_enqueued(worker: EmailWorker)
    end

    test "is withdrawn all the same when the payment does not allow the refund", %{
      host: host,
      meeting: meeting,
      payment: payment
    } do
      regated = held(meeting, first_announced_at: DateTime.utc_now(:second))

      assert {:error, {:refund_failed, :invalid_amount}} =
               Meetings.cancel_meeting_with_refund(regated, host.id, {:refund, 5001})

      assert {:ok, %{status: :cancelled}} = MeetingQueries.get_meeting(meeting.id)
      assert RefundQueries.list_for_payment(payment.id) == []
    end

    # The release leaves a meeting confirmed once before to its host.
    test "is refunded what the host chose when it had been a confirmed meeting", %{
      host: host,
      meeting: meeting,
      payment: payment
    } do
      StripeStub.expect(:create_refund, 1, &StripeStubResponses.refund(&1, "re_chosen"))
      regated = held(meeting, first_announced_at: DateTime.utc_now(:second))

      assert {:ok, %{status: :cancelled}} =
               Meetings.cancel_meeting_with_refund(regated, host.id, {:refund, 2000})

      assert [%{amount_cents: 2000, source: :cancellation, status: :succeeded}] =
               RefundQueries.list_for_payment(payment.id)
    end
  end

  # The host's cancellation email reports what they still hold for the
  # booking, read from the payment when the email is built. Announced before
  # the refund, it tells the host they owe money they have just paid back.
  describe "cancel_meeting_with_refund/3 and the cancellation email" do
    @cancellation_email [worker: EmailWorker, args: %{action: "send_cancellation_emails"}]

    # Queued with the cancellation, so stopping here still sends it, but held
    # back past the refund's own job.
    test "goes out only once the refund has gone through", %{host: host, meeting: meeting} do
      StripeStub.expect(:create_refund, 1, fn request ->
        assert [%{state: "scheduled", scheduled_at: due}] = all_enqueued(@cancellation_email)
        assert [%{scheduled_at: refund_due}] = all_enqueued(worker: ExecuteRefund)
        assert DateTime.after?(due, refund_due)
        StripeStubResponses.refund(request, "re_before_email")
      end)

      assert {:ok, _cancelled} =
               Meetings.cancel_meeting_with_refund(meeting, host.id, {:refund, 5000})

      assert [%{state: "available", args: %{"meeting_id" => meeting_id}}] =
               all_enqueued(@cancellation_email)

      assert meeting_id == meeting.id
    end

    test "still goes out when the refund fails", %{host: host, meeting: meeting} do
      StripeStub.expect(:create_refund, 1, {:error_fixture, "card_error"})

      assert {:error, {:refund_failed, _reason}} =
               Meetings.cancel_meeting_with_refund(meeting, host.id, {:refund, 5000})

      assert {:ok, %{status: :cancelled}} = MeetingQueries.get_meeting(meeting.id)
      assert [%{state: "available"}] = all_enqueued(@cancellation_email)
    end
  end

  describe "cancel_meeting_with_refund/3 by anyone else" do
    test "an attendee asking for a refund is refused before anything changes", %{
      attendee: attendee,
      meeting: meeting,
      payment: payment
    } do
      # Stubbed to succeed, so a refund that does not land was refused by the
      # rule and not by a missing stub.
      StripeStub.stub(
        :create_refund,
        StripeStubResponses.refund("re_should_not_happen")
      )

      assert {:error, :not_found} =
               Meetings.cancel_meeting_with_refund(meeting, attendee.id, {:refund, 5000})

      assert {:ok, %{status: :confirmed}} = MeetingQueries.get_meeting(meeting.id)

      reloaded = BookingPaymentQueries.get(payment.id)
      assert reloaded.refunded_amount_cents == 0
      assert reloaded.status == :paid
      assert StripeStub.requests(:create_refund) == []

      refute_enqueued(worker: SendBookingPaymentRefunded)
    end

    test "an attendee cancelling without a refund is refused too", %{
      attendee: attendee,
      meeting: meeting,
      payment: payment
    } do
      assert {:error, :not_found} =
               Meetings.cancel_meeting_with_refund(meeting, attendee.id, :none)

      assert {:ok, %{status: :confirmed}} = MeetingQueries.get_meeting(meeting.id)
      assert BookingPaymentQueries.get(payment.id).refunded_amount_cents == 0
    end
  end
end
