defmodule Tymeslot.MeetingPayments.RefundLegacyKeyTest do
  @moduledoc """
  A refund recorded for a job queued before refunds were recorded one by
  one carries the idempotency key that job used, and is replayed under it
  while Stripe keeps it, then attempted as any other.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :payments
  @moduletag :integration
  @moduletag :capture_log

  import Tymeslot.AdminAlertsCaptureHelpers
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.MeetingPayments.RefundQueries
  alias Tymeslot.MeetingPayments.Refunds
  alias Tymeslot.MeetingPayments.RefundSchema
  alias Tymeslot.MeetingPayments.Workers.ExecuteRefund
  alias Tymeslot.Repo
  alias Tymeslot.StripeFixtures
  alias Tymeslot.StripeStub
  alias Tymeslot.StripeStubResponses
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.Workers.SendBookingPaymentRefunded

  @refund_event [:tymeslot, :meeting_payments, :refund]

  setup :capture_scoped_admin_alerts

  setup do
    host = insert(:user)

    payment =
      insert(:paid_booking_payment, host_user_id: host.id, provider_account_id: "acct_OUTBOX")

    %{host: host, payment: payment}
  end

  # Its metadata replaces the fixture's: a refund sent under a legacy key
  # names its payment and no refund row.
  defp legacy_refund(id, payment, created_at) do
    "refund_with_charge"
    |> StripeFixtures.object(%{
      "id" => id,
      "amount" => 2_000,
      "created" => DateTime.to_unix(created_at),
      "charge" => %{"amount_refunded" => 2_000}
    })
    |> Map.put("metadata", %{"booking_payment_id" => payment.id})
  end

  describe "a refund with a legacy key" do
    setup %{payment: payment} do
      %{key: "late_payment_refund:#{payment.id}:late:2000", now: DateTime.utc_now()}
    end

    test "is replayed with its original request, naming no refund row, while Stripe keeps it",
         %{payment: payment, key: key, now: now} do
      refund =
        insert(:booking_payment_refund,
          booking_payment: payment,
          amount_cents: 2_000,
          legacy_idempotency_key: key,
          legacy_since: now
        )

      StripeStub.expect(:create_refund, StripeStubResponses.refund("re_LEGACY"))
      StripeStub.expect(:retrieve_refund, legacy_refund("re_LEGACY", payment, now))

      assert {:ok, %{status: :succeeded}} = Refunds.execute(refund, [])

      assert [%{form: form, headers: headers}] = StripeStub.requests(:create_refund)
      assert headers["idempotency-key"] == key
      refute Map.has_key?(form["metadata"], "tymeslot_refund_id")
      assert form["metadata"]["booking_payment_id"] == payment.id
    end

    test "is replayed again after an ambiguous attempt, even once the webhook recorded it",
         %{payment: payment, key: key, now: now} do
      refund =
        insert(:booking_payment_refund,
          booking_payment: payment,
          amount_cents: 2_000,
          legacy_idempotency_key: key,
          legacy_since: now
        )

      first_attempt = :counters.new(1, [])

      StripeStub.stub(:create_refund, fn request ->
        :counters.add(first_attempt, 1, 1)

        if :counters.get(first_attempt, 1) <= 3,
          do: {:transport_error, :timeout},
          else: StripeStubResponses.refund(request, "re_LEGACY")
      end)

      StripeStub.stub(:retrieve_refund, legacy_refund("re_LEGACY", payment, now))

      assert {:pending, _refund} = Refunds.execute(refund, [])

      # `charge.refunded` records the refund Stripe made meanwhile.
      payment =
        Repo.update!(
          Changeset.change(payment, status: :partially_refunded, refunded_amount_cents: 2_000)
        )

      assert :ok = perform_job(ExecuteRefund, %{refund_id: refund.id})

      assert StripeStub.requests(:list_refunds) == []
      keys = Enum.map(StripeStub.requests(:create_refund), & &1.headers["idempotency-key"])
      assert Enum.uniq(keys) == [key]
      assert %{status: :succeeded, provider_refund_id: "re_LEGACY"} = RefundQueries.get(refund.id)
      assert %{refunded_amount_cents: 2_000} = Repo.reload!(payment)
    end

    test "once Stripe may have dropped the key, adopts the refund it made since",
         %{payment: payment, key: key, now: now} do
      since = DateTime.add(now, -25, :hour)

      refund =
        insert(:booking_payment_refund,
          booking_payment: payment,
          amount_cents: 2_000,
          legacy_idempotency_key: key,
          legacy_since: since
        )

      made = legacy_refund("re_MADE_SINCE", payment, DateTime.add(since, 60, :second))
      StripeStub.expect(:list_refunds, StripeFixtures.list([made]))

      assert {:ok, %{provider_refund_id: "re_MADE_SINCE"}} = Refunds.execute(refund, [])
      assert StripeStub.requests(:create_refund) == []
    end

    test "once Stripe may have dropped the key, a refund made before it is not adopted",
         %{payment: payment, key: key, now: now} do
      since = DateTime.add(now, -25, :hour)

      refund =
        insert(:booking_payment_refund,
          booking_payment: payment,
          amount_cents: 2_000,
          legacy_idempotency_key: key,
          legacy_since: since
        )

      older = legacy_refund("re_OLDER", payment, DateTime.add(since, -1, :hour))
      StripeStub.expect(:list_refunds, StripeFixtures.list([older]))
      StripeStub.expect(:create_refund, StripeStubResponses.refund("re_FRESH"))

      assert {:ok, %{provider_refund_id: "re_FRESH"}} = Refunds.execute(refund, [])
    end

    test "once Stripe may have dropped the key, a refund already on a row is not adopted",
         %{payment: payment, key: key, now: now} do
      since = DateTime.add(now, -25, :hour)

      insert(:booking_payment_refund,
        booking_payment: payment,
        amount_cents: 2_000,
        status: :succeeded,
        provider_refund_id: "re_RECORDED"
      )

      refund =
        insert(:booking_payment_refund,
          booking_payment: payment,
          amount_cents: 2_000,
          legacy_idempotency_key: key,
          legacy_since: since
        )

      recorded = legacy_refund("re_RECORDED", payment, DateTime.add(since, 60, :second))
      StripeStub.expect(:list_refunds, StripeFixtures.list([recorded]))
      StripeStub.expect(:create_refund, StripeStubResponses.refund("re_FRESH"))

      assert {:ok, %{provider_refund_id: "re_FRESH"}} = Refunds.execute(refund, [])
    end

    test "once Stripe may have dropped the key, with nothing to adopt, is made under the attempt's key",
         %{payment: payment, key: key, now: now} do
      refund =
        insert(:booking_payment_refund,
          booking_payment: payment,
          amount_cents: 2_000,
          legacy_idempotency_key: key,
          legacy_since: DateTime.add(now, -25, :hour)
        )

      StripeStub.expect(:list_refunds, StripeFixtures.list([]))
      StripeStub.expect(:create_refund, StripeStubResponses.refund("re_FRESH"))

      assert {:ok, %{provider_refund_id: "re_FRESH"}} = Refunds.execute(refund, [])

      assert [%{form: form, headers: headers}] = StripeStub.requests(:create_refund)
      assert headers["idempotency-key"] == "tymeslot:refund:#{refund.id}:1"
      assert form["metadata"]["tymeslot_refund_id"] == refund.id
    end

    test "a replayed answer is read again, and a refund Stripe has ended since fails the row and comes off once",
         %{payment: payment, key: key, now: now} do
      # A `charge.refunded` total counted the refund while it was pending.
      payment =
        Repo.update!(
          Changeset.change(payment,
            status: :partially_refunded,
            refunded_amount_cents: 2_000,
            refunds_made_cents: 2_000
          )
        )

      refund =
        insert(:booking_payment_refund,
          booking_payment: payment,
          amount_cents: 2_000,
          legacy_idempotency_key: key,
          legacy_since: now
        )

      # Stripe replays the answer it stored when the key was first sent.
      StripeStub.expect(:create_refund, StripeStubResponses.refund("re_LEGACY"))

      StripeStub.expect(
        :retrieve_refund,
        "re_LEGACY"
        |> legacy_refund(payment, now)
        |> Map.merge(%{"status" => "failed", "charge" => %{"amount_refunded" => 0}})
      )

      ref = TelemetryCapture.attach([@refund_event])

      assert {:error, :refund_failed} = Refunds.execute(refund, [])

      # Two rows record it, the legacy refund and the request that found it
      # ended, but one refund failed.
      assert_received {@refund_event, ^ref, %{count: 1}, %{result: :failed}}
      refute_received {@refund_event, ^ref, _measurements, _metadata}
      refund_id = refund.id
      assert_received {:send_alert, :refund_failed, %{refund_id: ^refund_id}}
      refute_received {:send_alert, :refund_failed, _context}

      assert [%{path: retrieve_path}] = StripeStub.requests(:retrieve_refund)
      assert retrieve_path =~ "re_LEGACY"

      assert %{status: :failed, failure_code: "refund_failed", provider_refund_id: nil} =
               RefundQueries.get(refund.id)

      assert %{source: :legacy, status: :failed, amount_cents: 2_000} =
               RefundQueries.by_provider_refund_id("re_LEGACY")

      assert %{refunds_made_cents: 0, refunded_amount_cents: 0} = Repo.reload!(payment)
      refute_enqueued(worker: SendBookingPaymentRefunded)
    end

    test "a replayed refund reconciliation already recorded as failed fails the row without coming off again",
         %{payment: payment, key: key, now: now} do
      insert(:booking_payment_refund,
        booking_payment: payment,
        amount_cents: 2_000,
        source: :legacy,
        status: :failed,
        failure_code: "refund_failed",
        provider_refund_id: "re_LEGACY",
        settled_at: DateTime.utc_now(:second)
      )

      payment = Repo.update!(Changeset.change(payment, refunds_made_cents: 0))

      refund =
        insert(:booking_payment_refund,
          booking_payment: payment,
          amount_cents: 2_000,
          legacy_idempotency_key: key,
          legacy_since: now
        )

      StripeStub.expect(:create_refund, StripeStubResponses.refund("re_LEGACY"))

      StripeStub.expect(
        :retrieve_refund,
        "re_LEGACY"
        |> legacy_refund(payment, now)
        |> Map.merge(%{"status" => "failed", "charge" => %{"amount_refunded" => 0}})
      )

      assert {:error, :refund_failed} = Refunds.execute(refund, [])
      assert %{status: :failed, provider_refund_id: nil} = RefundQueries.get(refund.id)
      assert %{refunds_made_cents: 0} = Repo.reload!(payment)
    end

    test "a failed read of the replayed refund leaves the row pending",
         %{payment: payment, key: key, now: now} do
      refund =
        insert(:booking_payment_refund,
          booking_payment: payment,
          amount_cents: 2_000,
          legacy_idempotency_key: key,
          legacy_since: now
        )

      StripeStub.expect(:create_refund, StripeStubResponses.refund("re_LEGACY"))
      StripeStub.stub(:retrieve_refund, {:error_fixture, "api_error"})

      assert {:pending, _refund} = Refunds.execute(refund, [])
      assert %{status: :pending} = RefundQueries.get(refund.id)
    end

    test "once Stripe may have dropped the key, adopts a refund recorded only as a failed legacy one, and fails",
         %{payment: payment, key: key, now: now} do
      since = DateTime.add(now, -25, :hour)

      insert(:booking_payment_refund,
        booking_payment: payment,
        amount_cents: 2_000,
        source: :legacy,
        status: :failed,
        failure_code: "refund_failed",
        provider_refund_id: "re_MADE_SINCE",
        settled_at: DateTime.utc_now(:second)
      )

      refund =
        insert(:booking_payment_refund,
          booking_payment: payment,
          amount_cents: 2_000,
          legacy_idempotency_key: key,
          legacy_since: since
        )

      made =
        "re_MADE_SINCE"
        |> legacy_refund(payment, DateTime.add(since, 60, :second))
        |> Map.put("status", "failed")

      StripeStub.expect(:list_refunds, StripeFixtures.list([made]))

      assert {:error, :refund_failed} = Refunds.execute(refund, [])
      assert StripeStub.requests(:create_refund) == []
      assert %{status: :failed} = RefundQueries.get(refund.id)
    end

    test "is refused without the time it could first have been sent", %{payment: payment} do
      changeset =
        RefundSchema.request_changeset(%RefundSchema{}, %{
          booking_payment_id: payment.id,
          amount_cents: 2_000,
          source: :late_payment,
          legacy_idempotency_key: "late_payment_refund:x"
        })

      refute changeset.valid?
      assert changeset.errors[:legacy_since]
    end
  end
end
