defmodule Tymeslot.MeetingPayments.RefundOutcomeTest do
  use ExUnit.Case, async: true

  @moduletag :unit
  @moduletag :payments

  alias Tymeslot.MeetingPayments.Provider.Refund
  alias Tymeslot.MeetingPayments.RefundOutcome

  test "a committed refund succeeded" do
    refund = %Refund{id: "re_1", state: :committed}

    assert RefundOutcome.of_refund(refund) == {:succeeded, refund}
  end

  for {state, code} <- [failed: "refund_failed", canceled: "refund_canceled"] do
    test "a #{state} refund fails with its own code and its id" do
      assert RefundOutcome.of_refund(%Refund{id: "re_1", state: unquote(state)}) ==
               {:failed, unquote(code), "re_1"}
    end
  end

  test "a refund in a state the provider does not document is read again later" do
    assert RefundOutcome.of_refund(%Refund{id: "re_1", state: :unknown}) ==
             {:retry, {:unknown_refund_state, "re_1"}}
  end
end
