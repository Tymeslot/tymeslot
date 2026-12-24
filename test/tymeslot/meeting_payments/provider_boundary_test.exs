defmodule Tymeslot.MeetingPayments.ProviderBoundaryTest do
  @moduledoc """
  Meeting payments taken through a provider that is not Stripe
  (`Tymeslot.FakePaymentProvider`): a booking and a group seat paid, lapsed,
  refunded, disputed and disconnected. Each test ends by checking that Stripe
  was never called, so a direct call to it on any of these paths fails one.

  `DisputeLossBackfill` is not among them: it corrects payments Stripe took,
  from Stripe's own records, and calls it by design.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :payments
  @moduletag :integration
  @moduletag :capture_log

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.SeatCheckoutTestHelpers, only: [seat_host: 1, seat_price: 0, slot: 1]

  alias Tymeslot.FakePaymentProvider
  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.BookingPayments
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.CheckoutReconciliation
  alias Tymeslot.MeetingPayments.CheckoutSessions
  alias Tymeslot.MeetingPayments.ConnectAccountQueries
  alias Tymeslot.MeetingPayments.ConnectAccountRetirement
  alias Tymeslot.MeetingPayments.ConnectAccounts
  alias Tymeslot.MeetingPayments.Provider.Account
  alias Tymeslot.MeetingPayments.Provider.Charge
  alias Tymeslot.MeetingPayments.Provider.Checkout
  alias Tymeslot.MeetingPayments.Provider.Dispute
  alias Tymeslot.MeetingPayments.Provider.Event
  alias Tymeslot.MeetingPayments.Provider.Refund
  alias Tymeslot.MeetingPayments.RefundQueries
  alias Tymeslot.MeetingPayments.Refunds
  alias Tymeslot.MeetingPayments.Webhooks.CheckoutCompleted
  alias Tymeslot.MeetingPayments.Webhooks.DisputeClosed
  alias Tymeslot.MeetingPayments.Webhooks.DisputeOpened
  alias Tymeslot.MeetingPayments.Webhooks.FailAndExpire
  alias Tymeslot.MeetingPayments.Webhooks.RefundChanged
  alias Tymeslot.MeetingPayments.Webhooks.RefundsReported
  alias Tymeslot.MeetingPayments.Workers.ExecuteRefund
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Repo
  alias Tymeslot.StripeStub

  @account "host_account_1"

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      meeting_payments_enabled: true
    )

    FakePaymentProvider.install()

    host = insert(:user)
    insert(:profile, user: host, booking_theme: "1")

    account =
      insert(:connect_account,
        user: host,
        provider_account_id: @account,
        default_currency: "eur",
        charges_enabled: true
      )

    %{host: host, account: account}
  end

  defp open_booking(host) do
    meeting =
      insert(:meeting,
        organizer_user_id: host.id,
        meeting_type_ref:
          insert(:meeting_type, user: host, payment_required: true, price_cents: 5_000),
        attendee_email: "alice@example.com",
        status: :awaiting_payment
      )

    assert {:ok, %{checkout_url: url, booking_payment: payment}} =
             CheckoutSessions.create_session_for_booking(meeting)

    %{meeting: meeting, payment: payment, url: url}
  end

  defp paid_payment(host, attrs \\ []) do
    insert(
      :paid_booking_payment,
      Keyword.merge(
        [host_user_id: host.id, provider_account_id: @account, provider_charge_id: "charge_1"],
        attrs
      )
    )
  end

  defp event(object, id \\ "event_1", account_id \\ @account) do
    %Event{provider: :stripe, id: id, type: "test", account_id: account_id, object: object}
  end

  defp assert_stripe_untouched, do: assert(StripeStub.requests() == [])

  test "a booking is paid for and confirmed", %{host: host} do
    %{meeting: meeting, payment: payment, url: url} = open_booking(host)

    assert_received {:payment_provider, :open_checkout, [request]}

    assert %{
             account_id: @account,
             intent: {:checkout, meeting_id},
             reference: meeting_id,
             unit_price_cents: 5_000,
             quantity: 1,
             currency: "eur",
             customer_email: "alice@example.com"
           } = request

    assert meeting_id == meeting.id
    assert url == "https://provider.example/pay/" <> meeting.id
    assert payment.provider_checkout_id == "checkout_" <> meeting.id

    assert :ok =
             CheckoutCompleted.handle(
               event(%Checkout{
                 id: payment.provider_checkout_id,
                 state: :paid,
                 payment_id: "payment_1",
                 amount_cents: 5_000,
                 currency: "eur"
               })
             )

    assert %{
             status: :paid,
             provider_payment_id: "payment_1",
             provider_charge_id: "charge_of_payment_1",
             last_event_id: "event_1"
           } = Repo.reload!(payment)

    assert Repo.get!(MeetingSchema, meeting.id).status == :confirmed
    assert_stripe_untouched()
  end

  test "a group seat is paid for and taken" do
    ctx = seat_host(%{})
    meeting = slot(ctx)
    hold = insert(:seat_hold, meeting: meeting, email: "seat@example.com")

    assert {:ok, %{booking_payment: payment}} =
             CheckoutSessions.create_session_for_seat_hold(hold)

    assert_received {:payment_provider, :open_checkout, [request]}
    assert request.intent == {:seat_checkout, hold.id}
    assert request.reference == "seat_hold:" <> hold.id
    assert request.account_id == payment.provider_account_id

    paid = %Checkout{
      id: payment.provider_checkout_id,
      state: :paid,
      payment_id: "payment_seat",
      amount_cents: seat_price(),
      currency: "eur"
    }

    assert :ok = CheckoutCompleted.handle(event(paid, "event_1", payment.provider_account_id))

    assert [%{id: participant_id, email: "seat@example.com"}] =
             ParticipantQueries.list_live_for_meeting(meeting.id)

    assert %{
             status: :paid,
             participant_id: ^participant_id,
             provider_charge_id: "charge_of_payment_seat"
           } = Repo.reload!(payment)

    assert_stripe_untouched()
  end

  test "a checkout that lapses frees the time it held", %{host: host} do
    %{meeting: meeting, payment: payment} = open_booking(host)
    lapsed = event(%Checkout{id: payment.provider_checkout_id, state: :expired})

    assert :ok = FailAndExpire.handle(lapsed, :webhook_expired)

    assert Repo.reload!(payment).status == :failed
    assert Repo.get!(MeetingSchema, meeting.id).status == :expired
    assert_stripe_untouched()
  end

  test "a checkout whose event never came is settled by asking the provider", %{host: host} do
    %{meeting: meeting, payment: payment} = open_booking(host)
    checkout_id = payment.provider_checkout_id

    assert CheckoutReconciliation.reconcile(payment) == :skipped
    assert_received {:payment_provider, :fetch_checkout, [^checkout_id, @account]}

    FakePaymentProvider.install(
      fetch_checkout: fn id, _account_id ->
        {:ok,
         %Checkout{
           id: id,
           state: :paid,
           payment_id: "payment_1",
           amount_cents: 5_000,
           currency: "eur"
         }}
      end
    )

    assert CheckoutReconciliation.reconcile(payment) == :reconciled
    assert Repo.reload!(payment).status == :paid
    assert Repo.get!(MeetingSchema, meeting.id).status == :confirmed
    assert_stripe_untouched()
  end

  describe "a refund" do
    test "is made by the payment's provider", %{host: host} do
      payment = paid_payment(host)
      {:ok, refund} = Refunds.request_refund(payment, 2_000, :host, [])
      refund_id = refund.id

      assert :ok = perform_job(ExecuteRefund, %{"refund_id" => refund_id})

      assert_received {:payment_provider, :create_refund, [request, _opts]}

      assert %{
               charge_id: "charge_1",
               account_id: @account,
               amount_cents: 2_000,
               row_id: ^refund_id
             } = request

      assert %{status: :succeeded, provider_refund_id: "refund_of_charge_1"} =
               RefundQueries.get(refund_id)

      assert %{status: :partially_refunded, refunds_made_cents: 2_000} = Repo.reload!(payment)
      assert_stripe_untouched()
    end

    test "the provider refuses fails with the code the provider gives it", %{host: host} do
      FakePaymentProvider.install(create_refund: fn _request, _opts -> {:error, :declined} end)
      payment = paid_payment(host)
      {:ok, refund} = Refunds.request_refund(payment, 2_000, :host, [])

      perform_job(ExecuteRefund, %{"refund_id" => refund.id})

      assert_received {:payment_provider, :refund_failure, [:declined, _opts]}
      assert %{status: :failed, failure_code: "declined"} = RefundQueries.get(refund.id)
      assert %{status: :paid, refunds_made_cents: 0} = Repo.reload!(payment)
      assert_stripe_untouched()
    end

    test "whose answer never came is found at the provider, not asked for again",
         %{host: host} do
      FakePaymentProvider.install(
        create_refund: fn _request, _opts -> {:error, :timeout} end,
        refund_failure: fn reason, _opts -> {:retry, reason} end
      )

      payment = paid_payment(host)
      {:ok, refund} = Refunds.request_refund(payment, 2_000, :host, [])

      assert {:error, :pending} = perform_job(ExecuteRefund, %{"refund_id" => refund.id})
      assert_received {:payment_provider, :create_refund, [_request, _opts]}

      made = %Refund{
        id: "refund_1",
        state: :committed,
        charge_id: "charge_1",
        amount_cents: 2_000,
        row_id: refund.id,
        charge_refunded_cents: 2_000
      }

      FakePaymentProvider.install(
        list_refunds: fn "charge_1", @account -> {:ok, %{refunds: [made], more?: false}} end
      )

      assert :ok = perform_job(ExecuteRefund, %{"refund_id" => refund.id})

      refute_received {:payment_provider, :create_refund, _args}

      assert %{status: :succeeded, provider_refund_id: "refund_1"} = RefundQueries.get(refund.id)
      assert %{refunds_made_cents: 2_000} = Repo.reload!(payment)
      assert_stripe_untouched()
    end

    test "that ends failed after it was made is taken off the payment", %{host: host} do
      payment = paid_payment(host)
      {:ok, refund} = Refunds.request_refund(payment, 2_000, :host, [])
      assert :ok = perform_job(ExecuteRefund, %{"refund_id" => refund.id})
      assert %{refunds_made_cents: 2_000} = Repo.reload!(payment)

      ended = %Refund{
        id: "refund_of_charge_1",
        state: :failed,
        charge_id: "charge_1",
        amount_cents: 2_000,
        row_id: refund.id,
        charge_refunded_cents: 0
      }

      FakePaymentProvider.install(
        fetch_refund: fn "refund_of_charge_1", @account -> {:ok, ended} end
      )

      assert :ok = RefundChanged.handle(event(ended))

      assert %{status: :failed, failure_code: "refund_failed"} = RefundQueries.get(refund.id)
      assert %{status: :paid, refunds_made_cents: 0} = Repo.reload!(payment)
      assert_stripe_untouched()
    end

    test "made at the provider is recorded from its report", %{host: host} do
      payment = paid_payment(host)

      made = %Refund{
        id: "refund_dashboard",
        state: :committed,
        charge_id: "charge_1",
        amount_cents: 1_500,
        created_at: DateTime.utc_now(:second)
      }

      report = event(%Charge{charge_id: "charge_1", refunds: [made], refunded_cents: 1_500})

      assert :ok = RefundsReported.handle(report)

      assert %{source: :external, amount_cents: 1_500} =
               RefundQueries.by_provider_refund_id("refund_dashboard")

      assert %{status: :partially_refunded, refunds_made_cents: 1_500} = Repo.reload!(payment)
      assert_stripe_untouched()
    end
  end

  test "a dispute is opened and lost", %{host: host} do
    payment = paid_payment(host)
    dispute = %Dispute{id: "dispute_1", charge_id: "charge_1", amount_cents: 5_000}

    assert :ok = DisputeOpened.handle(event(dispute))

    assert %{status: :disputed, provider_dispute_id: "dispute_1"} = Repo.reload!(payment)

    assert :ok = DisputeClosed.handle(event(%{dispute | outcome: :lost}, "event_2"))

    assert %{status: :refunded, disputed_lost_cents: 5_000, refunds_made_cents: 0} =
             Repo.reload!(payment)

    assert_stripe_untouched()
  end

  test "a dispute that arrives before the checkout's completion finds its booking",
       %{host: host} do
    %{meeting: meeting, payment: payment} = open_booking(host)

    FakePaymentProvider.install(
      fetch_booking_reference: fn "payment_1", @account -> {:ok, meeting.id} end
    )

    dispute = %Dispute{
      id: "dispute_1",
      charge_id: "charge_1",
      payment_id: "payment_1",
      amount_cents: 5_000
    }

    assert :ok = DisputeOpened.handle(event(dispute))

    assert %{status: :disputed, provider_dispute_id: "dispute_1"} = Repo.reload!(payment)
    assert_stripe_untouched()
  end

  test "a receipt is read from the payment's provider", %{host: host} do
    assert BookingPayments.retrieve_receipt_url(paid_payment(host)) ==
             {:ok, "https://provider.example/receipts/charge_1"}

    assert_received {:payment_provider, :fetch_receipt_url, ["charge_1", @account]}
    assert_stripe_untouched()
  end

  describe "an account" do
    test "takes what its provider reports of it", %{host: host} do
      reported = %Account{
        provider: :stripe,
        id: @account,
        charges_enabled: false,
        payouts_enabled: false,
        details_submitted: true
      }

      FakePaymentProvider.install(fetch_account: fn @account -> {:ok, reported} end)

      assert :ok = ConnectAccounts.refresh_for_user(host.id)

      assert %{charges_enabled: false, details_submitted: true} =
               ConnectAccountQueries.live_for_user(host.id)

      assert_stripe_untouched()
    end

    test "disconnected has its open checkouts ended and its access revoked", %{host: host} do
      %{payment: payment} = open_booking(host)
      checkout_id = payment.provider_checkout_id

      assert {:ok, %{cancelled_count: 1}} = ConnectAccountRetirement.disconnect(host)

      assert_received {:payment_provider, :expire_checkout, [^checkout_id, @account]}
      assert_received {:payment_provider, :schedule_revocation, [@account, _delay]}

      assert %BookingPaymentSchema{status: :failed} =
               BookingPaymentQueries.by_checkout_session(checkout_id)

      assert ConnectAccountQueries.live_for_user(host.id) == nil
      assert_stripe_untouched()
    end
  end
end
