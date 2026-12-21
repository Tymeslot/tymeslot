defmodule Tymeslot.MeetingPayments.Refunds.Settlement do
  @moduledoc """
  Records how a refund ended at its provider, whoever learnt of it: an
  attempt (`RefundExecutor`) or a webhook (`Webhooks.RefundsReported`,
  `Webhooks.RefundChanged`).

  Every settlement is a conditional update of the refund's row on its
  status, so when an attempt and a webhook learn of one refund together,
  one of them settles it and the other finds it settled
  (`{:ok, refund, :already_settled}`) and does nothing more: the attendee
  is emailed once, and the refunded total moves once.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.Provider.Refund
  alias Tymeslot.MeetingPayments.Providers
  alias Tymeslot.MeetingPayments.RefundedTotal
  alias Tymeslot.MeetingPayments.RefundQueries
  alias Tymeslot.MeetingPayments.RefundReconciliation
  alias Tymeslot.MeetingPayments.Refunds.FailureNotice
  alias Tymeslot.MeetingPayments.RefundSchema
  alias Tymeslot.MeetingPayments.Telemetry
  alias Tymeslot.Repo
  alias Tymeslot.Workers.SendBookingPaymentRefunded

  # What a refund's source reports a status change as.
  @status_change_reasons %{
    host: :host_refund,
    cancellation: :cancellation_refund,
    approval_release: :approval_release_refund,
    late_payment: :late_payment_refund,
    series_host: :series_host_refund,
    external: :external_refund,
    legacy: :legacy_refund
  }

  # The failure code of a refund an operator settled failed
  # (`settle_by_hand/2`).
  @settled_by_hand "settled_by_hand"

  @type settled :: {:ok, RefundSchema.t(), :settled | :already_settled}

  @doc """
  Records `refund` as made at the provider as `made`, in one short
  transaction under its payment's row lock: the refund is settled
  `succeeded`, the payment's refunds made raised by its amount, up to
  the charge's refunded total (`RefundedTotal.with_refund_made/3`), its
  refunded total with them, and the attendee's email enqueued.
  `made` must carry that total (`charge_refunded_cents`), or nothing is
  recorded and `{:error, :charge_not_expanded}` is returned.

  A refund settled `failed` is settled again, since money the provider moved
  stands, and its reversal is reported (`FailureNotice.reversed/2`),
  unless the provider itself reported it ended: then `made` is the older
  word. One already `succeeded`, or failed by the provider, is
  `{:ok, refund, :already_settled}` and nothing else happens. Returns
  `{:error, :provider_refund_taken}` for a provider's refund another row
  records, and `{:error, :not_found}` for a refund gone.
  """
  @spec settle_succeeded(RefundSchema.t(), Refund.t()) :: settled() | {:error, term()}
  def settle_succeeded(%RefundSchema{} = refund, %Refund{} = made) do
    with {:ok, charge_total} <- charge_total(made, refund.booking_payment_id),
         do: record_succeeded(refund, made, charge_total)
  end

  defp record_succeeded(refund, made, charge_total) do
    attrs = %{status: :succeeded, provider_refund_id: made.id, settled_at: now()}

    recorded =
      Repo.transaction(fn ->
        with {:ok, locked} <- BookingPaymentQueries.get_for_update(refund.booking_payment_id),
             prior = RefundQueries.get_for_update(refund.id),
             {:ok, settled} <- RefundQueries.settle(refund, attrs),
             {:ok, _updated} <-
               record_refunded(
                 locked,
                 charge_total,
                 refund.amount_cents,
                 Map.fetch!(@status_change_reasons, refund.source)
               ) do
          enqueue_refund_email(locked)
          {settled, prior}
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case recorded do
      {:ok, {settled, %RefundSchema{status: :failed} = failed}} ->
        failure_reversed(failed, settled)
        made(settled)

      {:ok, {settled, _pending}} ->
        made(settled)

      {:error, :not_pending} ->
        already_settled(refund)

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Settles a pending `refund` `failed` with `code`, as the provider reported
  its refund `provider_refund_id` ending (`nil` for one never made), and
  reports it (`FailureNotice.deliver/2`). Not fenced by an attempt's claim:
  the provider's word decides, whichever attempt
  holds the refund. One already settled is
  `{:ok, refund, :already_settled}`, reported no further.
  """
  @spec settle_failed(RefundSchema.t(), String.t() | nil, String.t()) ::
          settled() | {:error, term()}
  def settle_failed(%RefundSchema{} = refund, provider_refund_id, code) when is_binary(code) do
    attrs = %{
      status: :failed,
      failure_code: code,
      provider_refund_id: provider_refund_id,
      settled_at: now()
    }

    case RefundQueries.settle_pending(refund, attrs) do
      {:ok, failed} ->
        FailureNotice.deliver(failed, code)
        Telemetry.refund(:failed)
        {:ok, failed, :settled}

      {:error, :not_pending} ->
        already_settled(refund)

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Settles a succeeded `refund` `failed`, once the provider reports `ended`,
  the refund it accepted, failed or canceled: the money went back to the
  host. In one transaction under the payment's row lock, the
  refund's amount is taken off the payment's refunds made
  (`RefundedTotal.with_refund_failed/2`, the one place a refund report
  lowers them) and its refunded total and status follow; then the failure
  is reported (`FailureNotice.deliver/2`), with code
  `Provider.Refund.failure_code/1`.
  A refund no longer `succeeded` is `{:ok, refund, :already_settled}`.
  """
  @spec fail_after_success(RefundSchema.t(), Refund.t()) :: settled() | {:error, term()}
  def fail_after_success(%RefundSchema{} = refund, %Refund{} = ended) do
    code = Refund.failure_code(ended)

    failed =
      Repo.transaction(fn ->
        with {:ok, locked} <- BookingPaymentQueries.get_for_update(refund.booking_payment_id),
             {:ok, failed} <-
               RefundQueries.fail_succeeded(refund, %{
                 status: :failed,
                 failure_code: code,
                 settled_at: now()
               }),
             {:ok, _updated} <- take_off(locked, refund.amount_cents) do
          failed
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case failed do
      {:ok, failed} ->
        Logger.warning("Refund Stripe accepted has failed; taken off the refunded total",
          refund_id: failed.id,
          booking_payment_id: failed.booking_payment_id,
          failure_code: code
        )

        FailureNotice.deliver(failed, code)
        Telemetry.refund(:failed)
        {:ok, failed, :settled}

      {:error, :not_succeeded} ->
        already_settled(refund)

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Records `made`, a refund of `payment` made outside Tymeslot (in the
  provider's dashboard), as a succeeded `:external` refund, or nothing when it
  is already recorded. In one transaction under the payment's row lock the
  refunds made are raised by its amount, up to the charge's refunded total,
  as for `settle_succeeded/2`, so a later failure of the refund
  (`fail_after_success/2`) takes off money that was counted. Nobody is
  emailed. `made` must carry that total, or nothing is recorded and
  `{:error, :charge_not_expanded}` is returned.
  """
  @spec record_external(BookingPaymentSchema.t(), Refund.t()) ::
          {:ok, RefundSchema.t() | nil} | {:error, term()}
  def record_external(%BookingPaymentSchema{id: payment_id}, %Refund{} = made) do
    changeset =
      RefundSchema.external_changeset(%RefundSchema{}, %{
        booking_payment_id: payment_id,
        amount_cents: made.amount_cents,
        provider_refund_id: made.id,
        settled_at: made.created_at || now()
      })

    with {:ok, charge_total} <- charge_total(made, payment_id) do
      Repo.transaction(fn ->
        with {:ok, locked} <- BookingPaymentQueries.get_for_update(payment_id),
             {:ok, %RefundSchema{} = recorded} <- RefundQueries.insert_reported(changeset),
             {:ok, _updated} <-
               record_refunded(locked, charge_total, recorded.amount_cents, :external_refund) do
          recorded
        else
          {:ok, nil} -> nil
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    end
  end

  @doc """
  Records `ended`, a refund of `payment` Tymeslot made before refunds were
  recorded one by one, as a failed `:legacy` refund, once the provider
  reports it failed or canceled: the money went back to the host. In one
  transaction under the payment's row lock the refund is recorded and its
  amount taken off the refunds made, down to the charge's refunded total at
  most (`RefundedTotal.with_legacy_refund_failed/3`). The record, whose
  failure code is `Provider.Refund.failure_code/1`, is what makes the amount
  come off once: a refund already recorded is `{:ok, nil}`, and so is
  one naming another payment.

  Reporting the failure is the caller's: reconciliation reports the record,
  while an attempt that finds it reports the row it fails for it.

  The charge's total bounds the fall, so `ended` without it (a refund the
  provider will no longer read, settled from the event's copy) is logged
  and left, `{:ok, nil}`.
  """
  @spec fail_legacy(BookingPaymentSchema.t(), Refund.t()) ::
          {:ok, RefundSchema.t() | nil} | {:error, term()}
  def fail_legacy(%BookingPaymentSchema{id: payment_id}, %Refund{} = ended) do
    code = Refund.failure_code(ended)

    changeset =
      RefundSchema.legacy_failed_changeset(%RefundSchema{}, %{
        booking_payment_id: payment_id,
        amount_cents: ended.amount_cents,
        provider_refund_id: ended.id,
        failure_code: code,
        settled_at: now()
      })

    with :ok <- names_payment(ended, payment_id),
         {:ok, charge_total} <- legacy_charge_total(ended, payment_id),
         {:ok, %RefundSchema{} = failed} <-
           record_legacy_failed(payment_id, changeset, charge_total) do
      Logger.warning("Refund made before refunds were recorded has failed; taken off",
        refund_id: failed.id,
        booking_payment_id: payment_id,
        stripe_refund_id: failed.provider_refund_id,
        failure_code: code
      )

      {:ok, failed}
    else
      :left -> {:ok, nil}
      other -> other
    end
  end

  defp record_legacy_failed(payment_id, changeset, charge_total) do
    Repo.transaction(fn ->
      with {:ok, locked} <- BookingPaymentQueries.get_for_update(payment_id),
           {:ok, %RefundSchema{} = failed} <- RefundQueries.insert_reported(changeset),
           {:ok, _updated} <-
             write_figures(
               locked,
               RefundedTotal.with_legacy_refund_failed(locked, charge_total, failed.amount_cents),
               :webhook_refund_failed
             ) do
        failed
      else
        {:ok, nil} -> nil
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp names_payment(%Refund{booking_payment_id: payment_id}, payment_id), do: :ok

  defp names_payment(ended, payment_id) do
    Logger.error("Refund made before refunds were recorded names another payment; left",
      booking_payment_id: payment_id,
      stripe_refund_id: ended.id
    )

    :left
  end

  defp legacy_charge_total(%Refund{charge_refunded_cents: total}, _payment_id)
       when is_integer(total),
       do: {:ok, total}

  defp legacy_charge_total(ended, payment_id) do
    Logger.warning("Ended refund made before refunds were recorded has no charge total; left",
      booking_payment_id: payment_id,
      stripe_refund_id: ended.id
    )

    :left
  end

  @doc """
  Settles a pending `refund` no attempt can, from what an operator read
  off the provider's dashboard: one whose charge's refunds the provider will
  not list (a Stripe account that revoked access), which therefore stays pending
  however often it is tried. `outcome` is one of:

    * `{:succeeded, provider_refund_id, charge_refunded_cents}`: the
      provider made the refund as `provider_refund_id` (`re_…` or `pyr_…` at
      Stripe; `c:Tymeslot.MeetingPayments.Provider.refund_id?/1`), and its
      charge shows `charge_refunded_cents` refunded in all, a total that
      includes this refund, so it lies between the refund's
      amount and the amount paid. Settled as
      `settle_succeeded/2` settles a refund reported made, never lowering
      the refunds already recorded.
    * `:failed`: the provider never made the refund, or made it and it
      failed. Settled as `settle_failed/3` settles one reported ended, with
      code `"settled_by_hand"`: the payment's figures stay as
      they are, since a pending refund never raised them, and the failure
      is reported to the admins and the host. Should the provider report the
      refund made after all, that report still settles it succeeded and
      voids the failure (`FailureNotice.reversed/2`).

  Refused, with nothing written: a refund not `pending`
  (`{:error, :not_pending}`), one an attempt holds the lease of now
  (`{:error, :attempt_in_flight}`), since its own answer may settle it, a
  malformed outcome (`{:error, :invalid_outcome}`), and a charge total
  outside the refund's bounds (`{:error, :charge_total_out_of_range}`).
  A refund a webhook settles between the check and the write is
  `{:ok, refund, :already_settled}`, as for any settlement.
  """
  @spec settle_by_hand(RefundSchema.t(), term()) ::
          settled()
          | {:error,
             :not_pending
             | :attempt_in_flight
             | :invalid_outcome
             | :charge_total_out_of_range
             | term()}
  def settle_by_hand(%RefundSchema{} = refund, outcome) do
    payment = BookingPaymentQueries.get(refund.booking_payment_id)

    with :ok <- valid_outcome(outcome, Providers.module_for(payment)),
         :ok <- stuck(refund),
         do: settle_outcome(refund, payment, outcome)
  end

  defp valid_outcome({:succeeded, id, total}, provider) when is_integer(total),
    do: if(provider.refund_id?(id), do: :ok, else: {:error, :invalid_outcome})

  defp valid_outcome(:failed, _provider), do: :ok
  defp valid_outcome(_outcome, _provider), do: {:error, :invalid_outcome}

  defp stuck(%RefundSchema{status: :pending} = refund) do
    if RefundQueries.leased?(refund), do: {:error, :attempt_in_flight}, else: :ok
  end

  defp stuck(%RefundSchema{}), do: {:error, :not_pending}

  defp settle_outcome(refund, payment, {:succeeded, provider_refund_id, total}) do
    if total in refund.amount_cents..payment.amount_cents//1 do
      settle_succeeded(refund, %Refund{
        id: provider_refund_id,
        state: :committed,
        amount_cents: refund.amount_cents,
        charge_refunded_cents: total
      })
    else
      {:error, :charge_total_out_of_range}
    end
  end

  defp settle_outcome(refund, _payment, :failed),
    do: settle_failed(refund, nil, @settled_by_hand)

  @doc """
  Brings `payment`'s recorded refunds in line with `reported`, the refunds
  the provider reports for its charge (`RefundReconciliation.plan/2`),
  one action at a time. A second refund made for one row is reported
  (`FailureNotice.duplicated/2`). A refund another row
  records is logged and passed over, since no retry changes that; any
  other failure stops there
  and is returned, for the webhook to be delivered again, and the actions
  already taken find their refunds settled the next time.
  """
  @spec reconcile(BookingPaymentSchema.t(), [Refund.t()]) :: :ok | {:error, term()}
  def reconcile(%BookingPaymentSchema{} = payment, reported) do
    payment.id
    |> RefundQueries.list_for_payment()
    |> RefundReconciliation.plan(reported)
    |> Enum.reduce_while(:ok, fn action, :ok ->
      case carry_out(payment, action) do
        {:error, :provider_refund_taken} ->
          Logger.error("Stripe refund already recorded on another refund",
            booking_payment_id: payment.id,
            stripe_refund_id: elem(action, 2).id
          )

          {:cont, :ok}

        {:error, _reason} = error ->
          {:halt, error}

        {:ok, _refund} ->
          {:cont, :ok}

        {:ok, _refund, _settled} ->
          {:cont, :ok}
      end
    end)
  end

  @doc """
  What `reported`, as an older report of `payment`'s charge shows them,
  still count as committed of refunds since reported ended
  (`RefundReconciliation.stale_committed_cents/2`).
  """
  @spec stale_committed_cents(BookingPaymentSchema.t(), [Refund.t()]) :: non_neg_integer()
  def stale_committed_cents(%BookingPaymentSchema{id: id}, reported),
    do:
      id
      |> RefundQueries.list_for_payment()
      |> RefundReconciliation.stale_committed_cents(reported)

  defp carry_out(_payment, {:settle_succeeded, refund, made}),
    do: settle_succeeded(refund, made)

  defp carry_out(_payment, {:settle_failed, refund, ended}),
    do: settle_failed(refund, ended.id, Refund.failure_code(ended))

  defp carry_out(_payment, {:fail_after_success, refund, ended}),
    do: fail_after_success(refund, ended)

  defp carry_out(payment, {:record_external, made}), do: record_external(payment, made)

  defp carry_out(payment, {:fail_legacy, ended}),
    do: payment |> fail_legacy(ended) |> report_failed_legacy()

  defp carry_out(_payment, {:duplicate, refund, second}) do
    FailureNotice.duplicated(refund, second)
    {:ok, refund}
  end

  # Reported once the settling transaction has committed: only the settlement
  # that wrote the row counts, whichever path made it.
  defp made(settled) do
    Telemetry.refund(:refunded)
    {:ok, settled, :settled}
  end

  defp already_settled(%RefundSchema{id: id}) do
    case RefundQueries.get(id) do
      %RefundSchema{} = current -> {:ok, current, :already_settled}
      nil -> {:error, :not_found}
    end
  end

  # Records a refund of `amount_cents` made of the `locked` payment,
  # its charge showing `charge_total` refunded, with the refunded total and
  # the status that follow (`RefundedTotal.with_refund_made/3`, under which
  # an open dispute stands).
  defp record_refunded(locked, charge_total, amount_cents, reason),
    do:
      write_figures(
        locked,
        RefundedTotal.with_refund_made(locked, charge_total, amount_cents),
        reason
      )

  defp take_off(locked, amount_cents),
    do:
      write_figures(
        locked,
        RefundedTotal.with_refund_failed(locked, amount_cents),
        :webhook_refund_failed
      )

  # The status change is reported to telemetry with `reason`.
  defp write_figures(locked, figures, reason) do
    with {:ok, updated} <- BookingPaymentQueries.update(locked, figures) do
      Telemetry.emit_status_changed(locked.status, updated.status, reason)
      {:ok, updated}
    end
  end

  # The refunded total of the refund's charge. Every caller asks the provider
  # for it, so its absence is a fault, refused rather than guessed at.
  defp charge_total(%Refund{charge_refunded_cents: total}, _payment_id) when is_integer(total),
    do: {:ok, total}

  defp charge_total(made, payment_id) do
    Logger.error("Stripe refund without its charge expanded; not recorded",
      booking_payment_id: payment_id,
      stripe_refund_id: made.id
    )

    {:error, :charge_not_expanded}
  end

  # Enqueues the attendee's refund email for `payment`. A failed insert is
  # logged and does not undo the refund.
  defp enqueue_refund_email(payment) do
    case %{booking_payment_id: payment.id} |> SendBookingPaymentRefunded.new() |> Oban.insert() do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to enqueue refund email",
          booking_payment_id: payment.id,
          reason: LogFormat.reason(reason)
        )

        :ok
    end
  end

  # Money the provider moved stands, even over a refund settled failed meanwhile
  # (`RefundQueries.settle/2`); that failure was reported, so its reversal
  # is too, once committed.
  defp failure_reversed(failed, settled) do
    Logger.warning("Refund settled failed was made at Stripe after all; recorded",
      refund_id: settled.id,
      failure_code: failed.failure_code,
      stripe_refund_id: settled.provider_refund_id
    )

    FailureNotice.reversed(settled, failed.failure_code)
  end

  defp now, do: DateTime.utc_now(:second)

  defp report_failed_legacy({:ok, %RefundSchema{} = failed} = result) do
    FailureNotice.deliver(failed, failed.failure_code)
    Telemetry.refund(:failed)
    result
  end

  defp report_failed_legacy(result), do: result
end
