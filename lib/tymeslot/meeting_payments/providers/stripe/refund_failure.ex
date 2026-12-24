defmodule Tymeslot.MeetingPayments.Providers.Stripe.RefundFailure do
  @moduledoc """
  What a refund call Stripe failed comes to, as
  `Tymeslot.MeetingPayments.RefundOutcome` describes it.

  Stripe keeps an idempotency key with the answer it gave under it, so what
  matters of a failure is whether Stripe stored one:

    * none: no answer arrived (a timeout, a dropped connection, in which
      case Stripe may have made the refund), or Stripe turned the request
      away before acting on it (a 409 for a request still in flight under
      the key, a 429). So is a refused or missing API key: Stripe acted on
      nothing, and configuration can fix it. The same key is sent again.
    * one a resend would only replay: a 5xx, after which Stripe may still
      have made the refund, or an idempotency error. The next attempt takes
      a new key. With `later_attempt: true`, so is a refusal saying the
      charge is refunded already: an earlier attempt's request may have
      refunded it without Stripe listing that refund yet, so the refusal
      does not fail the refund, and a later attempt finds that refund or,
      the job's last, fails it.

  Any other answer is a refusal no attempt will turn round.
  """

  alias Tymeslot.Integrations.Stripe.Error, as: StripeError
  alias Tymeslot.MeetingPayments.RefundOutcome

  @doc "A request for a refund."
  @spec of_request(StripeError.t() | :missing_api_key, later_attempt: boolean()) ::
          RefundOutcome.failure()
  def of_request(%StripeError{} = error, opts) do
    cond do
      unanswered?(error) -> {:retry, error}
      StripeError.retryable?(error) -> {:retry_new_key, error}
      error.type == "idempotency_error" -> {:retry_new_key, error}
      error.code == "charge_already_refunded" and opts[:later_attempt] -> {:retry_new_key, error}
      true -> {:failed, error.code || error.type}
    end
  end

  def of_request(:missing_api_key, _opts), do: {:retry, :missing_api_key}

  defp unanswered?(%StripeError{type: "api_connection_error"}), do: true
  defp unanswered?(%StripeError{status: status}) when status in [409, 429], do: true
  defp unanswered?(error), do: refused_key?(error)

  defp refused_key?(%StripeError{status: 401}), do: true
  defp refused_key?(%StripeError{type: "authentication_error"}), do: true
  defp refused_key?(_error), do: false

  @doc """
  A read of a charge's refunds, or of one refund. One a later read can get
  past is retried, as is a refused API key, which configuration can fix; any
  other refusal (a Connect account that revoked access, say) is
  `:unlistable`.
  """
  @spec of_read(StripeError.t() | :missing_api_key) :: RefundOutcome.read_failure()
  def of_read(%StripeError{} = error) do
    cond do
      StripeError.retryable?(error) -> {:retry, error}
      refused_key?(error) -> {:retry, error}
      true -> {:unlistable, error}
    end
  end

  def of_read(:missing_api_key), do: {:retry, :missing_api_key}
end
