defmodule Tymeslot.MeetingPayments.Providers.Stripe.RefundFailureTest do
  use ExUnit.Case, async: true

  @moduletag :unit
  @moduletag :payments

  alias Tymeslot.Integrations.Stripe.Error, as: StripeError
  alias Tymeslot.MeetingPayments.Providers.Stripe.RefundFailure

  describe "a Stripe error" do
    test "one with no answer is retried under the same key" do
      error = %StripeError{type: "api_connection_error", reason: :timeout}

      assert RefundFailure.of_request(error, later_attempt: false) == {:retry, error}
    end

    test "a conflict or a rate limit, which Stripe stores no answer for, keeps the key" do
      conflict = %StripeError{type: "idempotency_error", status: 409}
      rate_limited = %StripeError{type: "invalid_request_error", status: 429}

      assert RefundFailure.of_request(conflict, later_attempt: false) == {:retry, conflict}

      assert RefundFailure.of_request(rate_limited, later_attempt: false) ==
               {:retry, rate_limited}
    end

    test "a refused API key, which Stripe acts on nothing for, keeps the key" do
      unauthorised = %StripeError{type: "invalid_request_error", status: 401}
      authentication = %StripeError{type: "authentication_error", status: 403}

      assert RefundFailure.of_request(unauthorised, later_attempt: false) ==
               {:retry, unauthorised}

      assert RefundFailure.of_request(authentication, later_attempt: false) ==
               {:retry, authentication}
    end

    test "a 5xx, which Stripe replays under its key, is retried under a new one" do
      error = %StripeError{type: "api_error", status: 500}

      assert RefundFailure.of_request(error, later_attempt: false) == {:retry_new_key, error}
    end

    test "an idempotency error is retried under a new key" do
      error = %StripeError{type: "idempotency_error", status: 400}

      assert RefundFailure.of_request(error, later_attempt: false) == {:retry_new_key, error}
    end

    test "a charge refunded already fails the refund" do
      error = %StripeError{
        type: "invalid_request_error",
        code: "charge_already_refunded",
        status: 400
      }

      assert RefundFailure.of_request(error, later_attempt: false) ==
               {:failed, "charge_already_refunded"}
    end

    test "after an earlier attempt, a charge refunded already is retried under a new key" do
      error = %StripeError{
        type: "invalid_request_error",
        code: "charge_already_refunded",
        status: 400
      }

      assert RefundFailure.of_request(error, later_attempt: true) ==
               {:retry_new_key, error}
    end

    test "after an earlier attempt, any other refusal still fails the refund" do
      error = %StripeError{type: "card_error", code: "card_declined", status: 402}

      assert RefundFailure.of_request(error, later_attempt: true) ==
               {:failed, "card_declined"}
    end

    test "any other refusal fails the refund with its code" do
      error = %StripeError{type: "invalid_request_error", code: "amount_too_large", status: 400}

      assert RefundFailure.of_request(error, later_attempt: false) ==
               {:failed, "amount_too_large"}
    end

    test "a refusal without a code fails the refund with its type" do
      error = %StripeError{type: "card_error", status: 402}

      assert RefundFailure.of_request(error, later_attempt: false) == {:failed, "card_error"}
    end
  end

  test "a missing API key is retried, as configuration may yet be fixed" do
    assert RefundFailure.of_request(:missing_api_key, later_attempt: false) ==
             {:retry, :missing_api_key}
  end

  describe "a failed read of the charge's refunds" do
    test "one a later read can get past is retried" do
      error = %StripeError{type: "api_error", status: 500}

      assert RefundFailure.of_read(error) == {:retry, error}
    end

    test "one Stripe refuses for good leaves the refund unlistable, never failed" do
      error = %StripeError{type: "invalid_request_error", code: "account_invalid", status: 403}

      assert RefundFailure.of_read(error) == {:unlistable, error}
    end

    test "a refused API key is retried" do
      unauthorised = %StripeError{type: "invalid_request_error", status: 401}
      authentication = %StripeError{type: "authentication_error", status: 403}

      assert RefundFailure.of_read(unauthorised) == {:retry, unauthorised}
      assert RefundFailure.of_read(authentication) == {:retry, authentication}
    end

    test "a missing API key is retried" do
      assert RefundFailure.of_read(:missing_api_key) == {:retry, :missing_api_key}
    end
  end
end
