defmodule Tymeslot.MeetingPayments.RefundReconciliation do
  @moduledoc """
  What a payment's recorded refunds (`RefundSchema`) need, given the refunds
  the provider reports for its charge (`Provider.Refund`). Pure; `Refunds.reconcile/2` carries the
  plan out.

  A reported refund belongs to the row it names (`row_id`), unless that row
  records a different refund of the provider's, and otherwise to the row
  recording its id. Then:

    * a pending row is settled by the refund's state: `:committed` money has
      left the host (`:settle_succeeded`), `:failed` and `:canceled` has not
      (`:settle_failed`);
    * a succeeded row whose refund is reported ended has the money back with
      the host (`:fail_after_success`);
    * a failed row whose refund was made is reversed
      (`:settle_succeeded`), unless the row failed because the provider
      reported that same refund ended: such a refund is never revived, so a
      report saying otherwise is an older one arriving late. A row failed
      on anything else (its attempts ran out, or another attempt's refund
      failed) records no refund of the provider's, and is reversed;
    * a committed refund naming a row that records a different one is a
      second refund made for that row, the attendee refunded twice
      (`:duplicate`), for a person to put right. Its amount is in the
      charge's refunded total, which `Webhooks.RefundsReported` records, so
      it is counted without a row of its own;
    * a refund belonging to no row is recorded (`:record_external`) only
      when it names neither a row nor a payment, as one a host made in the
      provider's dashboard does, and only once committed. One naming its
      payment was made by Tymeslot before refunds were recorded, and is
      already in the payment's refunded total;
    * such a refund, naming its payment and no row, that is reported ended
      has the money back with the host (`:fail_legacy`). Recorded as
      it is taken off, so it is taken off once. A row sent under a legacy
      key makes such a refund too (`made_under_legacy_key?/2`), and its
      attempt records it the same way (`RefundExecutor`).

  Anything else, a row already in the state reported included, plans
  nothing, so a refund seen twice is acted on once.
  """

  alias Tymeslot.MeetingPayments.Provider.Refund
  alias Tymeslot.MeetingPayments.RefundSchema

  @clock_margin_seconds 5 * 60

  @type action ::
          {:settle_succeeded, RefundSchema.t(), Refund.t()}
          | {:settle_failed, RefundSchema.t(), Refund.t()}
          | {:fail_after_success, RefundSchema.t(), Refund.t()}
          | {:duplicate, RefundSchema.t(), Refund.t()}
          | {:record_external, Refund.t()}
          | {:fail_legacy, Refund.t()}

  @doc """
  The gap allowed between the provider's clock and ours, in seconds. It is taken
  in the safe direction: a refund counts as made since a row's
  `legacy_since` a little earlier, and a legacy key is trusted a little
  less long.
  """
  @spec clock_margin_seconds() :: pos_integer()
  def clock_margin_seconds, do: @clock_margin_seconds

  @doc """
  What `reported`, an older report, still counts as committed of the
  refunds since reported ended: the amounts of those whose row failed with
  the provider's own verdict. Taken off that report's charge total, which
  counted them then.
  """
  @spec stale_committed_cents([RefundSchema.t()], [Refund.t()]) :: non_neg_integer()
  def stale_committed_cents(rows, reported) when is_list(rows) and is_list(reported) do
    reported
    |> Enum.filter(&stale_committed?(&1, row_for(&1, rows)))
    |> Enum.reduce(0, &add_amount/2)
  end

  defp add_amount(%Refund{amount_cents: amount}, total) when is_integer(amount) and amount >= 0,
    do: total + amount

  @doc """
  Whether `row`, sent under a legacy idempotency key, may have made
  `refund`. Such a request names the payment but no row, so the refund is
  known by its payment and amount instead, and by being made no earlier than
  the key could have been sent.
  """
  @spec made_under_legacy_key?(RefundSchema.t(), Refund.t()) :: boolean()
  def made_under_legacy_key?(
        %RefundSchema{legacy_idempotency_key: key, legacy_since: %DateTime{} = since} = row,
        %Refund{created_at: %DateTime{} = created_at} = refund
      )
      when is_binary(key) do
    refund.booking_payment_id == row.booking_payment_id and
      refund.amount_cents == row.amount_cents and
      DateTime.to_unix(created_at) >= DateTime.to_unix(since) - @clock_margin_seconds
  end

  def made_under_legacy_key?(_row, _refund), do: false

  @spec plan([RefundSchema.t()], [Refund.t()]) :: [action()]
  def plan(rows, reported) when is_list(rows) and is_list(reported),
    do: Enum.flat_map(reported, &plan_refund(&1, rows))

  defp plan_refund(refund, rows) do
    case row_for(refund, rows) do
      nil -> unowned(named_row(refund, rows), refund)
      row -> action(row, refund)
    end
  end

  defp row_for(%Refund{id: id, row_id: row_id}, rows) when is_binary(row_id),
    do:
      Enum.find(rows, &(&1.id == row_id and &1.provider_refund_id in [nil, id])) ||
        recording(rows, id)

  defp row_for(%Refund{id: id}, rows), do: recording(rows, id)

  defp recording(rows, id) when is_binary(id), do: Enum.find(rows, &(&1.provider_refund_id == id))
  defp recording(_rows, _id), do: nil

  defp named_row(%Refund{row_id: row_id}, rows) when is_binary(row_id),
    do: Enum.find(rows, &(&1.id == row_id))

  defp named_row(_refund, _rows), do: nil

  defp action(%RefundSchema{status: :pending} = row, %Refund{state: :committed} = refund),
    do: [{:settle_succeeded, row, refund}]

  defp action(%RefundSchema{status: :pending} = row, %Refund{state: state} = refund)
       when state in [:failed, :canceled],
       do: [{:settle_failed, row, refund}]

  defp action(%RefundSchema{status: :succeeded} = row, %Refund{state: state} = refund)
       when state in [:failed, :canceled],
       do: [{:fail_after_success, row, refund}]

  defp action(%RefundSchema{status: :failed} = row, %Refund{state: :committed} = refund) do
    if ended_by_provider?(row, refund),
      do: [],
      else: [{:settle_succeeded, row, refund}]
  end

  defp action(%RefundSchema{}, _refund), do: []

  # A refund no row owns: `named` is the row it names, which records another
  # refund of the provider's, or nil.
  defp unowned(named, %Refund{id: id, state: :committed, amount_cents: amount} = refund)
       when is_binary(id) and is_integer(amount) and amount > 0,
       do: committed_unowned(named, refund)

  defp unowned(nil, %Refund{id: id, state: state, amount_cents: amount} = refund)
       when is_binary(id) and state in [:failed, :canceled] and is_integer(amount) and
              amount > 0 do
    if made_before_rows?(refund),
      do: [{:fail_legacy, refund}],
      else: []
  end

  defp unowned(_named, _refund), do: []

  defp committed_unowned(%RefundSchema{} = named, refund), do: [{:duplicate, named, refund}]

  defp committed_unowned(nil, %Refund{row_id: nil, booking_payment_id: nil} = refund),
    do: [{:record_external, refund}]

  defp committed_unowned(nil, _ours), do: []

  # A refund Tymeslot made before refunds were recorded one by one names its
  # payment and no row.
  defp made_before_rows?(%Refund{row_id: row_id, booking_payment_id: payment_id}),
    do: is_nil(row_id) and is_binary(payment_id)

  defp stale_committed?(
         %Refund{state: :committed, amount_cents: amount} = refund,
         %RefundSchema{status: :failed} = row
       )
       when is_integer(amount),
       do: ended_by_provider?(row, refund)

  defp stale_committed?(_refund, _row), do: false

  # Whether the row failed because the provider reported this very refund
  # ended. A row an attempt failed on another refund's verdict records no
  # refund of the provider's, so a refund an earlier attempt made still
  # reverses it.
  defp ended_by_provider?(
         %RefundSchema{failure_code: code, provider_refund_id: recorded},
         refund
       ),
       do: code in RefundSchema.ended_by_provider_codes() and recorded == refund.id
end
