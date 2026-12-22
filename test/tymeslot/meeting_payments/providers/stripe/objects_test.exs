defmodule Tymeslot.MeetingPayments.Providers.Stripe.ObjectsTest do
  use ExUnit.Case, async: true

  @moduletag :unit
  @moduletag :payments

  alias Tymeslot.MeetingPayments.Provider.Account
  alias Tymeslot.MeetingPayments.Provider.Charge
  alias Tymeslot.MeetingPayments.Provider.Checkout
  alias Tymeslot.MeetingPayments.Provider.Dispute
  alias Tymeslot.MeetingPayments.Provider.Refund
  alias Tymeslot.MeetingPayments.Providers.Stripe.Objects

  describe "checkout/1" do
    test "carries a session's identifiers, reference and total" do
      session = %{
        "id" => "cs_1",
        "url" => "https://checkout.stripe.com/cs_1",
        "client_reference_id" => "meeting-1",
        "payment_intent" => "pi_1",
        "amount_total" => 5_000,
        "currency" => "eur",
        "status" => "open",
        "payment_status" => "unpaid"
      }

      assert Objects.checkout(session) == %Checkout{
               id: "cs_1",
               state: :open,
               url: "https://checkout.stripe.com/cs_1",
               reference: "meeting-1",
               payment_id: "pi_1",
               amount_cents: 5_000,
               currency: "eur"
             }
    end

    for {status, payment_status, state} <- [
          {"open", "unpaid", :open},
          {"complete", "paid", :paid},
          {"complete", "unpaid", :processing},
          {"expired", "unpaid", :expired}
        ] do
      test "a #{status} session, #{payment_status}, is #{state}" do
        session = %{"status" => unquote(status), "payment_status" => unquote(payment_status)}

        assert Objects.checkout(session).state == unquote(state)
      end
    end
  end

  describe "refund/1" do
    for {status, state} <- [
          {"succeeded", :committed},
          {"pending", :committed},
          {"requires_action", :committed},
          {"failed", :failed},
          {"canceled", :canceled},
          {"undocumented", :unknown}
        ] do
      test "a #{status} refund is #{state}" do
        assert Objects.refund(%{"id" => "re_1", "status" => unquote(status)}).state ==
                 unquote(state)
      end
    end

    test "names the rows its metadata does, and the total of an expanded charge" do
      refund = %{
        "id" => "re_1",
        "status" => "succeeded",
        "amount" => 2_000,
        "created" => 1_795_000_000,
        "payment_intent" => "pi_1",
        "charge" => %{"id" => "ch_1", "amount_refunded" => 3_000},
        "metadata" => %{"tymeslot_refund_id" => "row-1", "booking_payment_id" => "payment-1"}
      }

      assert Objects.refund(refund) == %Refund{
               id: "re_1",
               state: :committed,
               charge_id: "ch_1",
               payment_id: "pi_1",
               amount_cents: 2_000,
               created_at: DateTime.from_unix!(1_795_000_000),
               row_id: "row-1",
               booking_payment_id: "payment-1",
               charge_refunded_cents: 3_000
             }
    end

    test "a charge not expanded gives its id and no total" do
      assert %Refund{charge_id: "ch_1", charge_refunded_cents: nil, row_id: nil} =
               Objects.refund(%{"id" => "re_1", "status" => "succeeded", "charge" => "ch_1"})
    end
  end

  describe "charge/1" do
    test "carries the refunds embedded in it" do
      charge = %{
        "id" => "ch_1",
        "payment_intent" => "pi_1",
        "amount_refunded" => 2_000,
        "refunds" => %{"data" => [%{"id" => "re_1", "status" => "succeeded"}]}
      }

      assert %Charge{
               charge_id: "ch_1",
               payment_id: "pi_1",
               refunded_cents: 2_000,
               refunds: [%Refund{id: "re_1", state: :committed}]
             } = Objects.charge(charge)
    end

    test "tells refunds it was not given apart from there being none" do
      assert Objects.charge(%{"id" => "ch_1"}).refunds == nil
      assert Objects.charge(%{"id" => "ch_1", "refunds" => %{"data" => []}}).refunds == []
    end
  end

  describe "dispute/1" do
    for {status, outcome} <- [
          {"won", :won},
          {"warning_closed", :won},
          {"prevented", :won},
          {"lost", :lost},
          {"under_review", nil},
          {"undocumented", nil}
        ] do
      test "#{status} settles #{inspect(outcome)}" do
        assert %Dispute{status: unquote(status), outcome: unquote(outcome)} =
                 Objects.dispute(%{"id" => "dp_1", "status" => unquote(status)})
      end
    end
  end

  test "account/1 reads the capabilities and what restricts them" do
    account = %{
      "id" => "acct_1",
      "country" => "DE",
      "default_currency" => "eur",
      "charges_enabled" => false,
      "payouts_enabled" => true,
      "details_submitted" => true,
      "requirements" => %{"disabled_reason" => "requirements.past_due"}
    }

    assert Objects.account(account) == %Account{
             provider: :stripe,
             id: "acct_1",
             country: "DE",
             default_currency: "eur",
             charges_enabled: false,
             payouts_enabled: true,
             details_submitted: true,
             disabled_reason: "requirements.past_due"
           }
  end
end
