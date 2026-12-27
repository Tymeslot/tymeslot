defmodule Tymeslot.MeetingPayments.Webhooks.SeriesCheckoutTest do
  @moduledoc """
  The Connect events of a paid series' one payment: found by its
  `series:<id>` reference or its PaymentIntent metadata, only from the
  account it was charged on, applied once however often Stripe (or the
  reconciliation sweep) delivers them.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :payments
  @moduletag :integration

  import Ecto.Query, only: [from: 2]
  import Mox, only: [stub: 3]
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.PaidSeriesTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.BookingSeries
  alias Tymeslot.CalendarMock

  alias Tymeslot.MeetingPayments.BookingPayments
  alias Tymeslot.MeetingPayments.HeldMeetings
  alias Tymeslot.MeetingPayments.Provider.Charge
  alias Tymeslot.MeetingPayments.Provider.Event
  alias Tymeslot.MeetingPayments.Providers.Stripe.Objects
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionCompleted
  alias Tymeslot.MeetingPayments.RefundSchema
  alias Tymeslot.MeetingPayments.Webhooks.PaymentLookup
  alias Tymeslot.MeetingPayments.Workers.ReconcileAwaitingPayments
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.StripeFixtures
  alias Tymeslot.StripeStub
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.SendBookingPaymentRefunded
  alias Tymeslot.Workers.SeriesAnnouncementWorker

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      meeting_payments_enabled: true
    )

    stub(CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end -> {:ok, []} end)

    stub(CalendarMock, :get_booking_integration_info, fn _context -> {:error, :no_integration} end)

    host = paid_host()
    expect_checkout()
    assert {:ok, :payment_required, %{series: series}} = book(host, paid_series_type(host), 3)

    %{series: series, payment: BookingPayments.payment_for_series(series.id)}
  end

  defp statuses,
    do:
      Repo.all(
        from(m in MeetingSchema,
          where: not is_nil(m.series_id),
          order_by: m.series_position,
          select: m.status
        )
      )

  defp total, do: 3 * price_cents()

  # Held long enough for the sweep, with `refunded` cents given back and no
  # completion recorded.
  defp reverse_early(payment, status, refunded) do
    payment
    |> Changeset.change(
      status: status,
      refunded_amount_cents: refunded,
      refunds_made_cents: refunded,
      inserted_at: DateTime.add(DateTime.utc_now(:second), -2, :hour)
    )
    |> Repo.update!()
  end

  defp complete(:webhook, series) do
    assert :ok =
             CheckoutSessionCompleted.handle(completed_event("evt_EARLY", series.id, total()))
  end

  defp complete(:sweep, series) do
    StripeStub.expect(
      :retrieve_checkout_session,
      completed_event("unused", series.id, total())["data"]["object"]
    )

    assert {:ok, %{reconciled: 1}} = perform_job(ReconcileAwaitingPayments, %{})
  end

  # A row whose Stripe ids were never attached (the attach failed, or a
  # charge event raced ahead of it).
  defp detach(payment) do
    payment
    |> Changeset.change(provider_checkout_id: nil, provider_payment_id: nil)
    |> Repo.update!()
  end

  # A Stripe envelope's session as the lookup takes it.
  defp checkout_event(%{"account" => account, "data" => %{"object" => session}}),
    do: event(account, Objects.checkout(session))

  defp event(account, object) do
    %Event{
      provider: :stripe,
      id: "evt_LOOKUP",
      type: "lookup",
      account_id: account,
      object: object
    }
  end

  test "a session event finds the payment by its series reference", %{
    series: series,
    payment: payment
  } do
    detach(payment)
    event = completed_event("evt_REF", series.id, total(), %{"id" => "cs_NOT_ATTACHED"})

    assert PaymentLookup.find_for_checkout(checkout_event(event)).id == payment.id

    # A meeting id where the series reference belongs finds nothing.
    [first | _rest] = Repo.all(from(m in MeetingSchema, where: m.series_id == ^series.id))
    by_meeting = put_in(event, ["data", "object", "client_reference_id"], first.id)
    assert PaymentLookup.find_for_checkout(checkout_event(by_meeting)) == nil
  end

  test "a charge event finds the payment by the series in its metadata", %{
    series: series,
    payment: payment
  } do
    detach(payment)

    StripeStub.expect(
      :retrieve_payment_intent,
      StripeFixtures.object("payment_intent_with_latest_charge", %{
        "id" => "pi_RACE",
        "metadata" => %{"series_id" => series.id}
      })
    )

    event = event(account(), %Charge{charge_id: "ch_UNLINKED", payment_id: "pi_RACE"})

    assert PaymentLookup.find_for_charge(event).id == payment.id

    assert [%{path: "/v1/payment_intents/pi_RACE", headers: headers}] =
             StripeStub.requests(:retrieve_payment_intent)

    assert headers["stripe-account"] == account()
  end

  test "an event from another account is ignored", %{series: series, payment: payment} do
    event =
      "evt_FOREIGN"
      |> completed_event(series.id, total())
      |> Map.put("account", "acct_SOMEONE_ELSE")

    assert PaymentLookup.find_for_checkout(checkout_event(event)) == nil
    assert :ok = CheckoutSessionCompleted.handle(event)

    assert Repo.reload!(payment).status == :pending
    assert statuses() == [:awaiting_payment, :awaiting_payment, :awaiting_payment]
  end

  test "the same event delivered twice confirms the series once", %{
    series: series,
    payment: payment
  } do
    event = completed_event("evt_TWICE", series.id, total())

    assert :ok = CheckoutSessionCompleted.handle(event)
    assert :ok = CheckoutSessionCompleted.handle(event)

    assert statuses() == [:confirmed, :confirmed, :confirmed]
    assert %{status: :paid, last_event_id: "evt_TWICE"} = Repo.reload!(payment)
    assert length(all_enqueued(worker: CalendarEventWorker, args: %{"action" => "create"})) == 3
    assert [_one] = all_enqueued(worker: SeriesAnnouncementWorker)
  end

  # A refund or a dispute at Stripe can be recorded while the payment is still
  # pending, so the completion, delivered or found by the sweep, comes to a
  # payment that is no longer pending.
  describe "a payment refunded or disputed before its completion" do
    for {status, refunded} <- [partially_refunded: 1_000, disputed: 0],
        by <- [:webhook, :sweep] do
      test "confirms the series if #{status}, completed by #{by}", ctx do
        reverse_early(ctx.payment, unquote(status), unquote(refunded))
        complete(unquote(by), ctx.series)

        assert %{
                 status: unquote(status),
                 refunded_amount_cents: unquote(refunded),
                 paid_at: %DateTime{}
               } = Repo.reload!(ctx.payment)

        assert statuses() == [:confirmed, :confirmed, :confirmed]
        assert [_one] = all_enqueued(worker: SeriesAnnouncementWorker)
      end
    end

    for by <- [:webhook, :sweep] do
      test "releases every session if refunded in full, completed by #{by}", ctx do
        [first | _rest] = BookingSeries.meetings(ctx.series.id)
        Phoenix.PubSub.subscribe(Tymeslot.PubSub, HeldMeetings.topic(first.id))

        reverse_early(ctx.payment, :refunded, total())
        LogCapture.attach(scope: :test)
        complete(unquote(by), ctx.series)

        assert %{meta: %{reason: :already_refunded, refund: :already_refunded}} =
                 LogCapture.await_log("series refused")

        assert %{status: :refunded, paid_at: %DateTime{}} = Repo.reload!(ctx.payment)
        assert statuses() == [:expired, :expired, :expired]
        assert_receive :expired

        assert Repo.all(RefundSchema) == []
        refute_enqueued(worker: SendBookingPaymentRefunded)
        refute_enqueued(worker: SeriesAnnouncementWorker)
        refute_enqueued(worker: CalendarEventWorker)
      end
    end

    # No session is stubbed, so asking Stripe for one would be an error.
    test "is not swept once its sessions no longer await payment", ctx do
      reverse_early(ctx.payment, :refunded, total())

      Repo.update_all(from(m in MeetingSchema, where: m.series_id == ^ctx.series.id),
        set: [status: :expired]
      )

      assert {:ok, %{reconciled: 0, skipped: 0, errors: 0}} =
               perform_job(ReconcileAwaitingPayments, %{})

      assert Repo.reload!(ctx.payment).paid_at == nil
    end
  end

  test "a completion for a different amount is not the series' payment", %{
    series: series,
    payment: payment
  } do
    assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_ONE", series.id, 5_000))

    assert Repo.reload!(payment).status == :pending
    assert statuses() == [:awaiting_payment, :awaiting_payment, :awaiting_payment]
  end

  test "the reconciliation sweep replays a stale series payment", %{
    series: series,
    payment: payment
  } do
    stale = DateTime.add(DateTime.utc_now(:second), -2, :hour)
    payment |> Changeset.change(inserted_at: stale) |> Repo.update!()

    StripeStub.expect(
      :retrieve_checkout_session,
      completed_event("unused", series.id, total())["data"]["object"]
    )

    assert {:ok, %{reconciled: 1}} = perform_job(ReconcileAwaitingPayments, %{})

    assert [%{path: path, headers: headers}] = StripeStub.requests(:retrieve_checkout_session)
    assert path == "/v1/checkout/sessions/" <> session_id()
    assert headers["stripe-account"] == account()

    assert statuses() == [:confirmed, :confirmed, :confirmed]
    assert Repo.reload!(payment).status == :paid
  end
end
