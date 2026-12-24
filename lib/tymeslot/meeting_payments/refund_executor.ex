defmodule Tymeslot.MeetingPayments.RefundExecutor do
  @moduledoc """
  Makes one attempt at a recorded refund (`RefundSchema`), outside any
  transaction, so a slow provider call never holds the payment's row lock.

  An attempt:

    1. Reloads the refund; a settled one returns its outcome and asks
       nothing of the provider.
    2. Backfills a missing charge id (`ChargeBackfill`). While none can be
       found the refund stays pending; on the job's last attempt it fails
       with `"missing_charge"`.
    3. Claims the attempt (`RefundQueries.claim_attempt/1`): its number is
       committed and a lease taken before the provider is called, so two
       executors never call it for one refund at once, and an attempt
       whose process dies leaves its idempotency key in use for the next.
       Releasing the lease and failing the refund apply only while this
       claim is the latest, so an attempt that outlived its lease decides
       nothing but a refund the provider made.
    4. From the second attempt on, lists the charge's refunds first and
       adopts the one made for this refund's row (`Provider.Refund`'s `row_id`):
       an earlier attempt may have been made without its answer arriving. A
       list that fails sends nothing. The job's last attempt only lists:
       with no attempt after it to find out how a new request ended, it
       never sends one, and fails the refund with `"retries_exhausted"`
       only once the list shows it was never made.
    5. Asks the provider for the refund under the key in use
       (`key_attempt`; see `RefundSchema`). An attempt following one the
       provider stored no answer for (a timeout, a request still in flight)
       sends that attempt's key again, so the provider returns the refund
       the earlier request made rather than making a second; the listing in
       step 4 alone cannot promise that, as a provider may not list a refund
       it is still making. Once it has stored an answer under a key that
       leaves the refund open (`RefundOutcome`'s `:retry_new_key`), the next
       attempt takes its own key, so it never replays that answer, and runs
       no sooner than `settle_wait_seconds/1` allows, giving the provider
       time to list a refund the answered request may have made.
       A refund carrying a `legacy_idempotency_key` replays that key, with
       the request first sent under it (which named no refund row), on
       every attempt until 24 hours after `legacy_since`, while the provider
       may keep it: steps 4 and the last attempt's rule do not apply then. A
       replay returns the answer stored when the key was first sent,
       so the refund it names is read again for its state now. From then
       on it is attempted as any other, from its first attempt on, and
       step 4 also adopts a refund of its payment and amount made since
       `legacy_since` and recorded on no row. Such a refund names no row,
       so one that has ended is recorded as a failed legacy refund
       (`Refunds.Settlement.fail_legacy/2`) before the row fails.
    6. Settles by the outcome (`RefundOutcome`): a refund the provider
       accepted is recorded by `Refunds.Settlement.settle_succeeded/2`, as the
       webhooks record one, so whichever learns of it first sends the
       attendee's one email; one to retry releases the lease; a refusal
       settles the refund `failed` and sends `Refunds.FailureNotice`.
  """

  require Logger

  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.ChargeBackfill
  alias Tymeslot.MeetingPayments.Provider.Refund
  alias Tymeslot.MeetingPayments.Provider.RefundRequest
  alias Tymeslot.MeetingPayments.Providers
  alias Tymeslot.MeetingPayments.RefundOutcome
  alias Tymeslot.MeetingPayments.RefundQueries
  alias Tymeslot.MeetingPayments.RefundReconciliation
  alias Tymeslot.MeetingPayments.Refunds.FailureNotice
  alias Tymeslot.MeetingPayments.Refunds.Settlement
  alias Tymeslot.MeetingPayments.RefundSchema
  alias Tymeslot.MeetingPayments.Telemetry
  alias Tymeslot.MeetingPayments.Workers.ExecuteRefund

  # How long Stripe, the only provider legacy keys were sent to, keeps an
  # idempotency key, trusted for a little less
  # (`RefundReconciliation.clock_margin_seconds/0`).
  @legacy_key_kept_seconds 24 * 60 * 60

  # How long a provider is given to list a refund that a request it answered
  # with an error (a 5xx, say) may still have made, before the next attempt
  # reads the list and, finding nothing, sends under a new key. Stripe
  # promises no bound on that lag, and 5xx answers come in incidents, when
  # it is at its longest. Too short a wait costs a second refund of money
  # the host may no longer hold; a long one costs only a refund made a few
  # minutes later after a rare error. Ten minutes also gives the
  # `charge.refunded` webhook time to record a refund the request made.
  @settle_seconds 10 * 60

  @type result ::
          {:ok, RefundSchema.t()}
          | {:pending, RefundSchema.t()}
          | {:stuck, RefundSchema.t()}
          | {:error, :not_found | :missing_charge | :refund_failed}

  @doc """
  How many seconds `refund` must wait before its next attempt. An attempt
  whose request the provider answered in a way that leaves the refund open gave
  up its key (`RefundOutcome`'s `:retry_new_key`, leaving `key_attempt`
  unset), and the next one, which sends under a new key, waits until
  #{@settle_seconds} seconds after that attempt began (its claim sets
  `updated_at`). Otherwise 0.
  """
  @spec settle_wait_seconds(RefundSchema.t()) :: non_neg_integer()
  def settle_wait_seconds(%RefundSchema{
        status: :pending,
        attempt: attempt,
        key_attempt: nil,
        updated_at: %DateTime{} = attempted_at
      })
      when attempt > 0,
      do: max(@settle_seconds - DateTime.diff(Clock.utc_now(), attempted_at, :second), 0)

  def settle_wait_seconds(%RefundSchema{}), do: 0

  @doc """
  Makes one attempt at `refund`; see the moduledoc. Raises `ArgumentError`
  inside a transaction.

  Options:

    * `:deadline_ms` (default 10 000): how long the provider call may take.
    * `:from_job` (default `false`): called by `ExecuteRefund`, whose own
      backoff schedules the next attempt. Otherwise a refund left pending
      has its job rescheduled to run at once, or in #{@settle_seconds}
      seconds when the next attempt is to send under a new key.
    * `:last_attempt` (default `false`): no attempt follows, so the attempt
      only looks for the refund at the provider (step 4), and a refund whose
      charge cannot be found fails.
  """
  @spec run(RefundSchema.t(), keyword()) :: result()
  def run(%RefundSchema{id: id}, opts) do
    if RefundQueries.in_transaction?(),
      do: raise(ArgumentError, "a refund is executed outside any transaction")

    opts = Keyword.validate!(opts, deadline_ms: 10_000, from_job: false, last_attempt: false)

    case RefundQueries.get(id) do
      %RefundSchema{status: :pending} = refund ->
        payment = BookingPaymentQueries.get(refund.booking_payment_id)
        with_charge(refund, payment, opts)

      settled_or_nil ->
        settled(settled_or_nil)
    end
  end

  defp settled(nil), do: {:error, :not_found}
  defp settled(%RefundSchema{status: :succeeded} = refund), do: {:ok, refund}
  defp settled(%RefundSchema{status: :failed}), do: {:error, :refund_failed}
  defp settled(%RefundSchema{status: :pending} = refund), do: {:pending, refund}

  defp with_charge(refund, %{provider_charge_id: charge} = payment, opts)
       when is_binary(charge) and charge != "",
       do: attempt(refund, payment, opts)

  defp with_charge(refund, payment, opts) do
    case ChargeBackfill.backfill(payment, payment.provider_payment_id) do
      {:ok, payment} ->
        attempt(refund, payment, opts)

      {:error, reason} ->
        Logger.warning("Refund waits for its payment's charge id",
          refund_id: refund.id,
          booking_payment_id: payment.id,
          reason: LogFormat.reason(reason)
        )

        if opts[:last_attempt] do
          with {:error, :refund_failed} <- claim_and_fail(refund, "missing_charge"),
               do: {:error, :missing_charge}
        else
          retry_later(refund, opts)
        end
    end
  end

  defp claim_and_fail(refund, code) do
    case RefundQueries.claim_attempt(refund) do
      {:ok, claimed} -> fail(claimed, code)
      :busy -> {:pending, refund}
      :not_pending -> refund.id |> RefundQueries.get() |> settled()
    end
  end

  defp attempt(refund, payment, opts) do
    case RefundQueries.claim_attempt(refund) do
      {:ok, claimed} ->
        claimed |> outcome(payment, opts) |> conclude(claimed, payment, opts)

      :busy ->
        {:pending, refund}

      :not_pending ->
        refund.id |> RefundQueries.get() |> settled()
    end
  end

  # A legacy key is replayed for as long as it may be kept, the last
  # attempt included: the replay can only return the one refund made under
  # that key, or make it if none was, so it never adds a refund a later
  # attempt could not account for, and the provider's answer is authoritative.
  # Once the key may be gone, the row is attempted as any other, looking
  # first for a refund the key made.
  defp outcome(refund, payment, opts) do
    cond do
      legacy_key_kept?(refund) ->
        refund |> create(payment, opts) |> replayed(payment)

      opts[:last_attempt] ->
        adopt(refund, payment, fn -> {:failed, "retries_exhausted"} end)

      refund.attempt == 1 and is_nil(refund.legacy_idempotency_key) ->
        created(refund, payment, opts)

      true ->
        adopt(refund, payment, fn -> created(refund, payment, opts) end)
    end
  end

  defp legacy_key_kept?(%RefundSchema{legacy_since: %DateTime{} = since}),
    do:
      DateTime.diff(DateTime.utc_now(), since, :second) <
        @legacy_key_kept_seconds - RefundReconciliation.clock_margin_seconds()

  defp legacy_key_kept?(_refund), do: false

  # A replayed key is answered with what was stored when the key was first
  # sent, which shows the refund as it stood then: one ended since would read
  # as made. The refund the answer names is read again for its state now. The
  # provider made it, so a failed read never fails the refund.
  defp replayed({:ok, %Refund{id: id}}, payment) when is_binary(id) do
    provider = Providers.module_for(payment)

    case provider.fetch_refund(id, payment.provider_account_id) do
      {:ok, made} -> made_outcome(made, payment)
      {:error, reason} -> provider.refund_read_failure(reason)
    end
  end

  defp replayed(answer, payment), do: classify(answer, payment, later_attempt: false)

  defp classify({:ok, made}, _payment, _opts), do: RefundOutcome.of_refund(made)

  defp classify({:error, reason}, payment, opts),
    do: Providers.module_for(payment).refund_failure(reason, opts)

  # A refund made under a legacy key names its payment and no row, as one
  # made before refunds were recorded does, and a reported charge total may
  # have counted it with no row settled. Ended, it is recorded as a failed
  # legacy refund (`Settlement.fail_legacy/2`), as reconciliation records it,
  # so its amount comes off the payment once whichever learns of it first,
  # and the row fails without it.
  defp made_outcome(%Refund{row_id: nil} = made, payment) do
    if Refund.ended?(made) do
      case Settlement.fail_legacy(payment, made) do
        {:ok, _recorded} -> {:failed, Refund.failure_code(made)}
        {:error, reason} -> {:retry, reason}
      end
    else
      RefundOutcome.of_refund(made)
    end
  end

  defp made_outcome(%Refund{} = made, _payment), do: RefundOutcome.of_refund(made)

  defp adopt(refund, payment, when_not_made) do
    case made_earlier(refund, payment) do
      {:ok, nil} -> when_not_made.()
      {:ok, made} -> made_outcome(made, payment)
      {:error, reason} -> Providers.module_for(payment).refund_read_failure(reason)
    end
  end

  defp created(refund, payment, opts) do
    refund
    |> create(payment, opts)
    |> classify(payment, later_attempt: refund.attempt > 1)
  end

  defp made_earlier(refund, payment) do
    with {:ok, %{refunds: refunds, more?: more?}} <-
           Providers.module_for(payment).list_refunds(
             payment.provider_charge_id,
             payment.provider_account_id
           ) do
      if more? do
        Logger.warning("Charge has more refunds than one page lists",
          refund_id: refund.id,
          booking_payment_id: payment.id
        )
      end

      {:ok, Enum.find(refunds, &made_for?(&1, refund))}
    end
  end

  # A refund carries the id of the row it was made for, except one sent
  # under a legacy key (`RefundReconciliation.made_under_legacy_key?/2`),
  # which must also be recorded on no row yet, since a payment can have
  # many refunds of one amount (a series refunded session by session). A
  # failed legacy record is no row's: reconciliation records one it cannot
  # tell from a legacy-key row's refund.
  defp made_for?(%Refund{row_id: nil} = made, refund),
    do:
      RefundReconciliation.made_under_legacy_key?(refund, made) and
        unowned?(RefundQueries.by_provider_refund_id(made.id))

  defp made_for?(%Refund{row_id: row_id}, refund), do: row_id == refund.id

  defp unowned?(nil), do: true
  defp unowned?(%RefundSchema{source: :legacy}), do: true
  defp unowned?(%RefundSchema{}), do: false

  defp create(refund, payment, opts) do
    Providers.module_for(payment).create_refund(
      request(refund, payment),
      deadline_ms: opts[:deadline_ms]
    )
  end

  # A legacy key is sent with the request first made under it, which named no
  # refund row, as a key is good only for the request it was sent with.
  defp request(%RefundSchema{legacy_idempotency_key: key} = refund, payment)
       when is_binary(key) do
    if legacy_key_kept?(refund),
      do: request(refund, payment, {:key, key}, nil),
      else: attempt_request(refund, payment)
  end

  defp request(refund, payment), do: attempt_request(refund, payment)

  # The key in use is set by the claim this attempt holds.
  defp attempt_request(%RefundSchema{id: id, key_attempt: key_attempt} = refund, payment)
       when is_integer(key_attempt),
       do: request(refund, payment, {:attempt, id, key_attempt}, id)

  defp request(refund, payment, idempotency, row_id) do
    %RefundRequest{
      charge_id: payment.provider_charge_id,
      account_id: payment.provider_account_id,
      amount_cents: refund.amount_cents,
      reason: refund.reason,
      metadata: metadata(payment),
      row_id: row_id,
      refund_application_fee?: fee_collected?(payment),
      idempotency: idempotency
    }
  end

  # A series payment names its series instead of a meeting.
  defp metadata(%{series_id: series_id} = payment) when is_binary(series_id),
    do: %{series_id: series_id, booking_payment_id: payment.id}

  defp metadata(payment), do: %{meeting_id: payment.meeting_id, booking_payment_id: payment.id}

  defp fee_collected?(%{application_fee_cents: fee}), do: is_integer(fee) and fee > 0

  defp conclude({:succeeded, made}, refund, _payment, opts),
    do: record_success(refund, made, opts)

  defp conclude({:retry, reason}, refund, _payment, opts) do
    Logger.warning("Refund attempt failed, to be retried",
      refund_id: refund.id,
      attempt: refund.attempt,
      reason: LogFormat.reason(reason)
    )

    RefundQueries.release(refund)
    retry_later(refund, opts)
  end

  defp conclude({:retry_new_key, reason}, refund, _payment, opts) do
    Logger.warning("Refund attempt failed, to be retried under a new key",
      refund_id: refund.id,
      attempt: refund.attempt,
      reason: LogFormat.reason(reason)
    )

    RefundQueries.release(refund, new_key: true)
    retry_later(refund, opts, @settle_seconds)
  end

  defp conclude({:failed, code}, refund, _payment, _opts), do: fail(refund, code)

  defp conclude({:failed, code, provider_refund_id}, refund, _payment, _opts),
    do: fail(refund, code, provider_refund_id)

  defp conclude({:unlistable, reason}, refund, _payment, _opts) do
    Logger.warning("Refund attempt cannot read the charge's refunds, left pending",
      refund_id: refund.id,
      reason: LogFormat.reason(reason)
    )

    RefundQueries.release(refund)
    FailureNotice.stuck(refund)
    Telemetry.refund(:stuck)
    {:stuck, refund}
  end

  defp record_success(refund, made, opts) do
    case Settlement.settle_succeeded(refund, made) do
      # Already settled, possibly failed: the provider's later verdict stands
      # over this attempt's answer.
      {:ok, settled, _settled_or_already} ->
        settled(settled)

      {:error, :not_found} ->
        {:error, :not_found}

      # The provider made the refund; the next attempt adopts it and records it.
      {:error, reason} ->
        Logger.error("Refund made at Stripe could not be recorded",
          refund_id: refund.id,
          stripe_refund_id: made.id,
          reason: LogFormat.reason(reason)
        )

        RefundQueries.release(refund)
        retry_later(refund, opts)
    end
  end

  # A refund the provider ended records the provider's id for it, which marks
  # the failure as its verdict on it (`RefundSchema.ended_by_provider_codes/0`).
  # One another row already holds is failed without it.
  defp fail(claimed, code, provider_refund_id \\ nil) do
    attrs = %{
      status: :failed,
      failure_code: code,
      provider_refund_id: provider_refund_id,
      settled_at: now()
    }

    case RefundQueries.settle_claimed(claimed, attrs) do
      {:ok, failed} ->
        FailureNotice.deliver(failed, code)
        Telemetry.refund(:failed)
        {:error, :refund_failed}

      {:error, :provider_refund_taken} ->
        fail(claimed, code)

      {:error, :not_pending} ->
        claimed.id |> RefundQueries.get() |> settled()
    end
  end

  defp retry_later(refund, opts, seconds \\ 0) do
    unless opts[:from_job], do: ExecuteRefund.reschedule(refund.id, in: seconds)
    Telemetry.refund(:retrying)
    {:pending, refund}
  end

  defp now, do: DateTime.utc_now(:second)
end
