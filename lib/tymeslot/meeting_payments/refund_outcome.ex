defmodule Tymeslot.MeetingPayments.RefundOutcome do
  @moduledoc """
  What one attempt at a refund came to (`RefundExecutor`).

    * `{:succeeded, refund}`: the provider accepted the refund. One it has
      not finished is money committed there, so it counts as made.
    * `{:retry, reason}`: a later attempt may succeed, and the provider
      stored no answer under the request's idempotency key, so the next
      attempt sends the same key. The provider may have made the refund all
      the same. A refund answered in a state the provider does not document is
      retried too: it exists, so failing it would free its share of the
      balance for a second one. A later attempt reads it again, and resending
      its key can only return the same refund.
    * `{:retry_new_key, reason}`: a later attempt may succeed, but the
      provider stored an answer under the key that a resend would only
      replay. The next attempt re-reads the charge's refunds and sends under
      a new key.
    * `{:failed, code}`: the provider refused the refund; no attempt will
      turn that round.
    * `{:failed, code, refund_id}`: the provider made the refund and ended
      it, with code `Provider.Refund.failure_code/1`. The id is recorded with
      the failure, which marks it as the provider's own verdict on that
      refund, so a later report of it as made is known to be older.
    * `{:unlistable, reason}`: the provider will not say which refunds the
      charge has, so nobody can tell whether an earlier attempt made this
      one. It is left pending for a person to look at.

  Which of them a failed call is, only the provider can tell
  (`c:Tymeslot.MeetingPayments.Provider.refund_failure/2`,
  `c:Tymeslot.MeetingPayments.Provider.refund_read_failure/1`).
  """

  alias Tymeslot.MeetingPayments.Provider.Refund

  @type read_failure :: {:retry, term()} | {:unlistable, term()}
  @type failure :: {:retry, term()} | {:retry_new_key, term()} | {:failed, String.t()}

  @type t ::
          {:succeeded, Refund.t()}
          | {:failed, String.t(), String.t()}
          | failure()
          | read_failure()

  @doc "What a refund the provider answered with comes to."
  @spec of_refund(Refund.t()) :: t()
  def of_refund(%Refund{state: :committed} = refund), do: {:succeeded, refund}

  def of_refund(%Refund{state: state, id: id} = refund) when state in [:failed, :canceled],
    do: {:failed, Refund.failure_code(refund), id}

  def of_refund(%Refund{state: :unknown, id: id}), do: {:retry, {:unknown_refund_state, id}}
end
