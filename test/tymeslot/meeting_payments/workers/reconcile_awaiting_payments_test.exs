defmodule Tymeslot.MeetingPayments.Workers.ReconcileAwaitingPaymentsTest do
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :payments
  @moduletag :integration

  import ExUnit.CaptureLog
  import Ecto.Query

  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.RefundSchema
  alias Tymeslot.MeetingPayments.Workers.ReconcileAwaitingPayments
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Repo
  alias Tymeslot.StripeFixtures
  alias Tymeslot.StripeStub
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker

  defp insert_stale_pending(opts) do
    inserted_at =
      Keyword.get_lazy(opts, :inserted_at, fn ->
        DateTime.utc_now() |> DateTime.add(-2, :hour) |> DateTime.truncate(:second)
      end)

    meeting = insert(:meeting, Keyword.get(opts, :meeting, status: :awaiting_payment))

    bp =
      insert(
        :booking_payment,
        Keyword.merge(
          [
            meeting: meeting,
            status: :pending,
            provider_account_id: "acct_TEST",
            provider_checkout_id: Keyword.get(opts, :session_id, "cs_RECONCILE_STALE")
          ],
          Keyword.get(opts, :payment, [])
        )
      )

    # Backdate inserted_at to make the row stale.
    {1, _result} =
      Repo.update_all(
        from(b in BookingPaymentSchema, where: b.id == ^bp.id),
        set: [inserted_at: inserted_at]
      )

    {meeting, Repo.reload!(bp)}
  end

  defp paid_session(id, meeting, bp, payment_intent) do
    StripeFixtures.object("checkout_session_paid", %{
      "id" => id,
      "payment_status" => "paid",
      "status" => "complete",
      "client_reference_id" => meeting.id,
      "payment_intent" => payment_intent,
      "amount_total" => bp.amount_cents,
      "currency" => bp.currency
    })
  end

  describe "perform/1" do
    test "polls Stripe and reconciles a paid session to paid+confirmed" do
      {meeting, bp} = insert_stale_pending(session_id: "cs_RECONCILE_PAID")

      StripeStub.expect(
        :retrieve_checkout_session,
        paid_session("cs_RECONCILE_PAID", meeting, bp, "pi_RECONCILE_RECONCILED")
      )

      assert {:ok, %{reconciled: 1, skipped: 0}} =
               perform_job(ReconcileAwaitingPayments, %{})

      assert [%{path: "/v1/checkout/sessions/cs_RECONCILE_PAID", headers: headers}] =
               StripeStub.requests(:retrieve_checkout_session)

      assert headers["stripe-account"] == "acct_TEST"

      reloaded = BookingPaymentQueries.get(bp.id)
      assert reloaded.status == :paid
      assert reloaded.paid_at
      assert reloaded.provider_payment_id == "pi_RECONCILE_RECONCILED"

      {:ok, reloaded_meeting} = MeetingQueries.get_meeting(meeting.id)
      assert reloaded_meeting.status == :confirmed
    end

    test "polls Stripe and reconciles an expired session to failed+expired" do
      {meeting, bp} = insert_stale_pending(session_id: "cs_RECONCILE_EXPIRED")

      StripeStub.expect(
        :retrieve_checkout_session,
        StripeFixtures.object("checkout_session_expired", %{
          "id" => "cs_RECONCILE_EXPIRED",
          "payment_status" => "unpaid",
          "status" => "expired",
          "client_reference_id" => meeting.id
        })
      )

      assert {:ok, %{reconciled: 1, skipped: 0}} =
               perform_job(ReconcileAwaitingPayments, %{})

      assert [%{path: "/v1/checkout/sessions/cs_RECONCILE_EXPIRED", headers: headers}] =
               StripeStub.requests(:retrieve_checkout_session)

      assert headers["stripe-account"] == "acct_TEST"

      reloaded = BookingPaymentQueries.get(bp.id)
      assert reloaded.status == :failed

      {:ok, reloaded_meeting} = MeetingQueries.get_meeting(meeting.id)
      assert reloaded_meeting.status == :expired
    end

    test "a handler failure is logged and leaves the payment pending for the next sweep" do
      {meeting, bp} = insert_stale_pending(session_id: "cs_RECONCILE_HANDLER_FAILS")

      StripeStub.expect(
        :retrieve_checkout_session,
        paid_session("cs_RECONCILE_HANDLER_FAILS", meeting, bp, "pi_RECONCILE_HANDLER_FAILS")
      )

      # The handler's calendar enqueue fails, so it answers `{:error, :retry_later, _}`.
      JobRefusal.refuse_inserts(JobRefusal.all(), :queue_not_available)

      log =
        capture_log(fn ->
          assert {:ok, %{reconciled: 1, skipped: 0}} =
                   perform_job(ReconcileAwaitingPayments, %{})
        end)

      assert log =~ "ReconcileAwaitingPayments handler failed"
      assert BookingPaymentQueries.get(bp.id).status == :pending
    end

    # The host cancelled the booking while its checkout was open, and the
    # attendee paid all the same: the sweep records the payment and its
    # refund once, and the row is off its list from then on.
    test "settles a paid session of a cancelled booking once, then leaves it" do
      {meeting, bp} =
        insert_stale_pending(
          session_id: "cs_RECONCILE_CANCELLED_PAID",
          meeting: [status: :cancelled, cancelled_at: DateTime.utc_now(:second)]
        )

      StripeStub.expect(
        :retrieve_checkout_session,
        paid_session("cs_RECONCILE_CANCELLED_PAID", meeting, bp, "pi_RECONCILE_CANCELLED_PAID")
      )

      assert {:ok, %{reconciled: 1}} = perform_job(ReconcileAwaitingPayments, %{})

      assert %{status: :paid} = BookingPaymentQueries.get(bp.id)
      assert [%{source: :late_payment, amount_cents: 5000}] = Repo.all(RefundSchema)
      assert {:ok, %{status: :cancelled}} = MeetingQueries.get_meeting(meeting.id)

      # No Stripe stub left: a second poll of the session fails the test.
      assert {:ok, %{reconciled: 0, skipped: 0, errors: 0}} =
               perform_job(ReconcileAwaitingPayments, %{})

      assert [%{path: "/v1/checkout/sessions/cs_RECONCILE_CANCELLED_PAID"}] =
               StripeStub.requests(:retrieve_checkout_session)
    end

    test "leaves still-open sessions alone" do
      {meeting, bp} = insert_stale_pending(session_id: "cs_RECONCILE_OPEN")

      StripeStub.expect(
        :retrieve_checkout_session,
        StripeFixtures.object("checkout_session_payment", %{
          "id" => "cs_RECONCILE_OPEN",
          "payment_status" => "unpaid",
          "status" => "open",
          "client_reference_id" => meeting.id
        })
      )

      assert {:ok, %{reconciled: 0, skipped: 1}} =
               perform_job(ReconcileAwaitingPayments, %{})

      reloaded = BookingPaymentQueries.get(bp.id)
      assert reloaded.status == :pending

      {:ok, reloaded_meeting} = MeetingQueries.get_meeting(meeting.id)
      assert reloaded_meeting.status == :awaiting_payment
    end

    test "skips fresh pending payments" do
      now = DateTime.utc_now(:second)

      insert_stale_pending(
        inserted_at: DateTime.add(now, -10, :minute),
        session_id: "cs_RECONCILE_FRESH"
      )

      # No Stripe stub: any request fails the test.
      assert {:ok, %{reconciled: 0, skipped: 0}} =
               perform_job(ReconcileAwaitingPayments, %{})
    end

    test "tolerates Stripe errors and reports them in the result" do
      {_meeting, bp} = insert_stale_pending(session_id: "cs_RECONCILE_ERR")

      StripeStub.stub(:retrieve_checkout_session, {:error_fixture, "api_error"})

      assert {:ok, %{reconciled: 0, skipped: 0, errors: 1}} =
               perform_job(ReconcileAwaitingPayments, %{})

      reloaded = BookingPaymentQueries.get(bp.id)
      assert reloaded.status == :pending
    end
  end

  # The refund or the dispute was recorded while the payment was pending, and
  # the completion that would have settled the booking never arrived.
  describe "perform/1 for a payment refunded or disputed before its completion" do
    for {status, refunded} <- [partially_refunded: 2000, disputed: 0] do
      test "confirms the booking if #{status}, once" do
        {meeting, bp} = insert_reversed_early(unquote(status), unquote(refunded))

        assert {:ok, %{reconciled: 1}} = perform_job(ReconcileAwaitingPayments, %{})

        assert %{
                 status: unquote(status),
                 refunded_amount_cents: unquote(refunded),
                 paid_at: %DateTime{}
               } = Repo.reload!(bp)

        assert {:ok, %{status: :confirmed}} = MeetingQueries.get_meeting(meeting.id)
        assert_enqueued(worker: EmailWorker)

        # No Stripe stub left: a second poll of the session would be an error.
        assert {:ok, %{reconciled: 0, skipped: 0, errors: 0}} =
                 perform_job(ReconcileAwaitingPayments, %{})
      end
    end

    test "releases a booking refunded in full, telling nobody" do
      {meeting, bp} = insert_reversed_early(:refunded, 5000)

      assert {:ok, %{reconciled: 1}} = perform_job(ReconcileAwaitingPayments, %{})

      assert %{status: :refunded, paid_at: %DateTime{}} = Repo.reload!(bp)
      assert {:ok, %{status: :expired}} = MeetingQueries.get_meeting(meeting.id)
      assert Repo.all(RefundSchema) == []
      refute_enqueued(worker: EmailWorker)
      refute_enqueued(worker: CalendarEventWorker)
    end

    # No Stripe stub in the tests below: a poll of the session is an error.
    for status <- [:confirmed, :completed, :cancelled, :expired] do
      test "leaves the payment of a #{status} booking alone" do
        {_meeting, bp} =
          insert_stale_pending(
            meeting: [status: unquote(status)],
            payment: [status: :refunded, refunded_amount_cents: 5000]
          )

        assert_nothing_swept()
        assert Repo.reload!(bp).paid_at == nil
      end
    end

    test "leaves one recorded already alone" do
      insert_stale_pending(
        payment: [
          status: :refunded,
          refunded_amount_cents: 5000,
          paid_at: DateTime.utc_now(:second)
        ]
      )

      assert_nothing_swept()
    end

    test "leaves a fresh one to its webhook" do
      insert_stale_pending(
        inserted_at: DateTime.add(DateTime.utc_now(:second), -10, :minute),
        payment: [status: :disputed]
      )

      assert_nothing_swept()
    end

    test "leaves a group seat's to the sweep of its hold" do
      insert_stale_pending(payment: [status: :disputed, seat_payment: true])

      assert_nothing_swept()
    end
  end

  defp insert_reversed_early(status, refunded) do
    {meeting, bp} =
      insert_stale_pending(
        session_id: "cs_RECONCILE_EARLY",
        payment: [status: status, refunded_amount_cents: refunded]
      )

    StripeStub.expect(
      :retrieve_checkout_session,
      paid_session("cs_RECONCILE_EARLY", meeting, bp, "pi_RECONCILE_EARLY")
    )

    {meeting, bp}
  end

  defp assert_nothing_swept do
    assert {:ok, %{reconciled: 0, released: 0, skipped: 0, errors: 0}} =
             perform_job(ReconcileAwaitingPayments, %{})
  end
end
