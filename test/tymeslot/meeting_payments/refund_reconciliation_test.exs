defmodule Tymeslot.MeetingPayments.RefundReconciliationTest do
  use ExUnit.Case, async: true

  @moduletag :unit
  @moduletag :payments

  alias Ecto.UUID
  alias Tymeslot.MeetingPayments.Provider.Refund
  alias Tymeslot.MeetingPayments.RefundReconciliation
  alias Tymeslot.MeetingPayments.RefundSchema

  @payment_id "9f0c3a52-6d0e-4c0b-9f6e-3a1d2b7c8e01"

  defp row(attrs) do
    struct!(
      %RefundSchema{
        id: UUID.generate(),
        booking_payment_id: @payment_id,
        amount_cents: 2_000,
        source: :host,
        status: :pending
      },
      attrs
    )
  end

  defp reported(state, attrs, id \\ "re_1"),
    do: struct!(%Refund{id: id, amount_cents: 2_000, state: state}, attrs)

  defp made_for(row, state), do: reported(state, row_id: row.id)

  describe "a pending row" do
    test "settles succeeded when its refund is committed" do
      pending = row(status: :pending)
      refund = made_for(pending, :committed)

      assert RefundReconciliation.plan([pending], [refund]) ==
               [{:settle_succeeded, pending, refund}]
    end

    test "is left alone by a refund in a state its provider does not document" do
      pending = row(status: :pending)

      assert RefundReconciliation.plan([pending], [made_for(pending, :unknown)]) == []
    end

    for state <- [:failed, :canceled] do
      test "settles failed when its refund is reported #{state}" do
        pending = row(status: :pending)
        refund = made_for(pending, unquote(state))

        assert RefundReconciliation.plan([pending], [refund]) == [
                 {:settle_failed, pending, refund}
               ]
      end
    end

    test "is matched by the Stripe refund it records when the metadata names no row" do
      pending = row(status: :pending, provider_refund_id: "re_1")
      refund = reported(:committed, %{})

      assert RefundReconciliation.plan([pending], [refund]) ==
               [{:settle_succeeded, pending, refund}]
    end
  end

  describe "a succeeded row" do
    for state <- [:failed, :canceled] do
      test "fails after success when its refund is reported #{state}" do
        succeeded = row(status: :succeeded, provider_refund_id: "re_1")
        refund = made_for(succeeded, unquote(state))

        assert RefundReconciliation.plan([succeeded], [refund]) ==
                 [{:fail_after_success, succeeded, refund}]
      end
    end

    test "a refund seen twice plans nothing the second time" do
      succeeded = row(status: :succeeded, provider_refund_id: "re_1")

      assert RefundReconciliation.plan([succeeded], [made_for(succeeded, :committed)]) == []
    end

    test "a second committed Stripe refund naming it is a duplicate" do
      succeeded = row(status: :succeeded, provider_refund_id: "re_1")
      second = reported(:committed, %{row_id: succeeded.id}, "re_2")

      assert RefundReconciliation.plan([succeeded], [second]) ==
               [{:duplicate, succeeded, second}]
    end

    test "a second committed Stripe refund another row records is that row's" do
      succeeded = row(status: :succeeded, provider_refund_id: "re_1")
      other = row(status: :succeeded, provider_refund_id: "re_2")
      second = reported(:committed, %{row_id: succeeded.id}, "re_2")

      assert RefundReconciliation.plan([succeeded, other], [second]) == []
    end

    test "is not taken for a second Stripe refund naming it" do
      succeeded = row(status: :succeeded, provider_refund_id: "re_1")
      second = reported(:failed, %{row_id: succeeded.id}, "re_2")

      assert RefundReconciliation.plan([succeeded], [second]) == []
    end
  end

  describe "a failed row" do
    test "Tymeslot failed is settled succeeded when Stripe made its refund after all" do
      failed = row(status: :failed, failure_code: "retries_exhausted")
      refund = made_for(failed, :committed)

      assert RefundReconciliation.plan([failed], [refund]) == [
               {:settle_succeeded, failed, refund}
             ]
    end

    test "failed on another attempt's refund is settled succeeded by one Stripe made" do
      failed = row(status: :failed, failure_code: "refund_failed")
      refund = made_for(failed, :committed)

      assert RefundReconciliation.plan([failed], [refund]) == [
               {:settle_succeeded, failed, refund}
             ]
    end

    test "Stripe failed stays failed whatever an older report says" do
      failed = row(status: :failed, failure_code: "refund_failed", provider_refund_id: "re_1")

      assert RefundReconciliation.plan([failed], [made_for(failed, :committed)]) == []
    end

    test "in its final state matching Stripe's plans nothing" do
      failed = row(status: :failed, failure_code: "refund_canceled", provider_refund_id: "re_1")

      assert RefundReconciliation.plan([failed], [made_for(failed, :canceled)]) == []
    end
  end

  describe "a refund belonging to no row" do
    test "a dashboard refund is recorded as external" do
      refund = reported(:committed, %{})

      assert RefundReconciliation.plan([row(status: :succeeded)], [refund]) ==
               [{:record_external, refund}]
    end

    for state <- [:failed, :canceled] do
      test "a #{state} dashboard refund is not recorded" do
        assert RefundReconciliation.plan([], [reported(unquote(state), %{})]) == []
      end
    end

    test "a pre-release Tymeslot refund is ignored" do
      refund = reported(:committed, %{booking_payment_id: @payment_id})

      assert RefundReconciliation.plan([], [refund]) == []
    end

    for state <- [:failed, :canceled] do
      test "a #{state} pre-release Tymeslot refund fails as legacy" do
        refund = reported(unquote(state), %{booking_payment_id: @payment_id})

        assert RefundReconciliation.plan([], [refund]) == [{:fail_legacy, refund}]
      end
    end

    test "an ended pre-release refund a row records is that row's" do
      failed =
        row(
          status: :failed,
          failure_code: "refund_failed",
          provider_refund_id: "re_1",
          source: :legacy
        )

      refund = reported(:failed, %{booking_payment_id: @payment_id})

      assert RefundReconciliation.plan([failed], [refund]) == []
    end

    test "an ended refund naming a row is not a legacy one" do
      refund =
        reported(:failed, %{
          row_id: UUID.generate(),
          booking_payment_id: @payment_id
        })

      assert RefundReconciliation.plan([], [refund]) == []
    end

    test "an ended refund a pending legacy-key row may have made fails as legacy too" do
      since = ~U[2026-11-20 10:00:00Z]
      keyed = row(legacy_idempotency_key: "series_refund:1", legacy_since: since)

      refund =
        :failed
        |> reported(%{booking_payment_id: @payment_id})
        |> Map.put(:created_at, DateTime.add(since, 60, :second))

      assert RefundReconciliation.plan([keyed], [refund]) == [{:fail_legacy, refund}]
    end

    test "one naming a row that is not the payment's is ignored" do
      refund = reported(:committed, %{row_id: UUID.generate()})

      assert RefundReconciliation.plan([row(status: :pending)], [refund]) == []
    end
  end

  test "plans each refund of the charge in order" do
    pending = row(status: :pending)
    succeeded = row(status: :succeeded, provider_refund_id: "re_2")
    settled = made_for(pending, :committed)
    failed = reported(:failed, %{row_id: succeeded.id}, "re_2")
    dashboard = reported(:committed, %{}, "re_3")

    assert RefundReconciliation.plan([pending, succeeded], [settled, failed, dashboard]) == [
             {:settle_succeeded, pending, settled},
             {:fail_after_success, succeeded, failed},
             {:record_external, dashboard}
           ]
  end

  describe "made_under_legacy_key?/2" do
    setup do
      since = ~U[2026-11-20 10:00:00Z]

      made =
        :failed
        |> reported(%{booking_payment_id: @payment_id})
        |> Map.put(:created_at, since)

      %{
        keyed: row(legacy_idempotency_key: "series_refund:1", legacy_since: since),
        made: made,
        since: since
      }
    end

    test "is true of a refund of the row's payment and amount made since its key",
         %{keyed: keyed, made: made} do
      assert RefundReconciliation.made_under_legacy_key?(keyed, made)
    end

    test "is false of a refund made before the key, within the clock margin only",
         %{keyed: keyed, made: made, since: since} do
      margin = RefundReconciliation.clock_margin_seconds()
      within = %{made | created_at: DateTime.add(since, -margin, :second)}
      before = %{made | created_at: DateTime.add(since, -margin - 1, :second)}

      assert RefundReconciliation.made_under_legacy_key?(keyed, within)
      refute RefundReconciliation.made_under_legacy_key?(keyed, before)
    end

    test "is false of another amount, another payment, or a row without a legacy key",
         %{keyed: keyed, made: made} do
      refute RefundReconciliation.made_under_legacy_key?(keyed, %{made | amount_cents: 500})

      other_payment = %{made | booking_payment_id: UUID.generate()}
      refute RefundReconciliation.made_under_legacy_key?(keyed, other_payment)

      refute RefundReconciliation.made_under_legacy_key?(row([]), made)
    end
  end

  describe "stale_committed_cents/2" do
    test "counts what an older report still shows committed of refunds Stripe failed" do
      stripe_failed =
        row(status: :failed, failure_code: "refund_failed", provider_refund_id: "re_1")

      tymeslot_failed = row(status: :failed, failure_code: "retries_exhausted")
      succeeded = row(status: :succeeded, provider_refund_id: "re_3")

      report = [
        made_for(stripe_failed, :committed),
        reported(:committed, %{row_id: tymeslot_failed.id}, "re_2"),
        reported(:committed, %{}, "re_3"),
        reported(:failed, %{}, "re_4")
      ]

      assert RefundReconciliation.stale_committed_cents(
               [stripe_failed, tymeslot_failed, succeeded],
               report
             ) == 2_000
    end

    test "is zero when the report already shows the refund ended" do
      failed = row(status: :failed, failure_code: "refund_canceled", provider_refund_id: "re_1")

      assert RefundReconciliation.stale_committed_cents([failed], [made_for(failed, :canceled)]) ==
               0
    end
  end
end
