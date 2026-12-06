defmodule Tymeslot.MeetingPaymentsTest do
  @moduledoc """
  Covers the `Tymeslot.MeetingPayments` facade functions with logic of their
  own: `platform_configured?/0` (the predicate the admin settings UI uses to
  decide whether the "Meeting payments" toggle is unlockable; a real Stripe
  platform secret key must be present, and the `"sk_test_fake"` placeholder
  shipped in dev/test fixtures does not count), `connect_display_state/1`,
  `host_currency/1`, and the refund figures the payments screen reads
  (`refund_owed_cents/1`, `refundable_ignoring_pending?/1`).
  """

  use Tymeslot.DataCase, async: true
  @moduletag :payments

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.MeetingPayments

  describe "platform_configured?/0" do
    test "returns false when no Stripe platform key is set" do
      with_scoped_config(:tymeslot, :stripe_secret_key, nil)

      refute MeetingPayments.platform_configured?()
    end

    test "returns false when the dev/test placeholder key is set" do
      with_scoped_config(:tymeslot, :stripe_secret_key, "sk_test_fake")

      refute MeetingPayments.platform_configured?()
    end

    test "returns false when the platform key is an empty string" do
      with_scoped_config(:tymeslot, :stripe_secret_key, "")

      refute MeetingPayments.platform_configured?()
    end

    test "returns true when a real platform key is set" do
      with_scoped_config(:tymeslot, :stripe_secret_key, "sk_test_51Hxxxxxxxxxxxxxxxxxxxxxx")

      assert MeetingPayments.platform_configured?()
    end

    test "returns true for a restricted key" do
      with_scoped_config(:tymeslot, :stripe_secret_key, "rk_test_51Hxxxxxxxxxxxxxxxxxxxxxx")

      assert MeetingPayments.platform_configured?()
    end
  end

  describe "host_currency/1" do
    test "returns the live Connect account's default currency" do
      user = insert(:user)
      insert(:connect_account, user: user, default_currency: "gbp")

      assert MeetingPayments.host_currency(user.id) == "gbp"
    end

    test "falls back to eur when the live account has no default currency" do
      user = insert(:user)
      insert(:connect_account, user: user, default_currency: nil)

      assert MeetingPayments.host_currency(user.id) == "eur"
    end

    test "falls back to eur when the live account's default currency is blank" do
      user = insert(:user)
      insert(:connect_account, user: user, default_currency: "")

      assert MeetingPayments.host_currency(user.id) == "eur"
    end

    test "ignores a soft-deleted account's currency" do
      user = insert(:user)

      insert(:connect_account,
        user: user,
        default_currency: "gbp",
        deleted_at: DateTime.utc_now(:second)
      )

      assert MeetingPayments.host_currency(user.id) == "eur"
    end

    test "falls back to eur when the host has no Connect account" do
      user = insert(:user)

      assert MeetingPayments.host_currency(user.id) == "eur"
    end

    test "falls back to eur without a user" do
      assert MeetingPayments.host_currency(nil) == "eur"
    end
  end

  describe "account_currency/1" do
    test "returns the live account's currency, even one outside the allowlist" do
      user = insert(:user)
      insert(:connect_account, user: user, default_currency: "ron")

      assert MeetingPayments.account_currency(user.id) == "ron"
      assert MeetingPayments.host_currency(user.id) == "eur"
    end

    test "falls back to eur without an account currency or a user" do
      user = insert(:user)
      insert(:connect_account, user: user, default_currency: nil)

      assert MeetingPayments.account_currency(user.id) == "eur"
      assert MeetingPayments.account_currency(nil) == "eur"
    end
  end

  describe "charges_enabled_for_user?/1" do
    test "accepts a supported or a legacy two-decimal currency, and nothing else" do
      for {currency, expected} <- [{"eur", true}, {"ron", true}, {"jpy", false}, {nil, false}] do
        user = insert(:user)
        insert(:connect_account, user: user, default_currency: currency, charges_enabled: true)

        assert MeetingPayments.charges_enabled_for_user?(user.id) == expected, inspect(currency)
      end
    end
  end

  describe "charge_currency/1" do
    # Stored prices are hundredths: in a zero-decimal currency 4500 would read
    # as ¥4,500, a hundred times the price, so a currency checkout cannot
    # charge has no price to show.
    test "is a supported or a legacy two-decimal currency, and nil for any other" do
      for {currency, expected} <- [{"eur", "eur"}, {"ron", "ron"}, {"jpy", nil}, {nil, nil}] do
        user = insert(:user)
        insert(:connect_account, user: user, default_currency: currency, charges_enabled: true)

        assert MeetingPayments.charge_currency(user.id) == expected, inspect(currency)
      end
    end

    test "is nil while the account cannot take charges, or there is none" do
      user = insert(:user)
      assert MeetingPayments.charge_currency(user.id) == nil

      insert(:connect_account, user: user, default_currency: "eur", charges_enabled: false)
      assert MeetingPayments.charge_currency(user.id) == nil
    end
  end

  describe "connect_display_state/1" do
    test "maps a missing account to :not_connected" do
      assert MeetingPayments.connect_display_state(nil) == :not_connected
    end

    test "maps a soft-deleted account to :deleted" do
      account = %{deleted_at: DateTime.utc_now(), details_submitted: true}

      assert MeetingPayments.connect_display_state(account) == :deleted
    end

    test "maps an unsubmitted account to :incomplete" do
      account = %{deleted_at: nil, details_submitted: false}

      assert MeetingPayments.connect_display_state(account) == :incomplete
    end

    test "maps a submitted account with a disabled_reason to :restricted" do
      account = %{
        deleted_at: nil,
        details_submitted: true,
        disabled_reason: "requirements.past_due"
      }

      assert MeetingPayments.connect_display_state(account) == :restricted
    end

    test "maps a submitted account with charges and payouts enabled to :ready" do
      account = %{
        deleted_at: nil,
        details_submitted: true,
        disabled_reason: nil,
        charges_enabled: true,
        payouts_enabled: true,
        default_currency: "eur"
      }

      assert MeetingPayments.connect_display_state(account) == :ready
    end

    test "keeps a ready account in a legacy two-decimal currency :ready, since it is charged" do
      account = %{
        deleted_at: nil,
        details_submitted: true,
        disabled_reason: nil,
        charges_enabled: true,
        payouts_enabled: true,
        default_currency: "ron"
      }

      assert MeetingPayments.connect_display_state(account) == :ready
    end

    test "maps a ready account in a currency checkout cannot charge to :unsupported_currency" do
      account = %{
        deleted_at: nil,
        details_submitted: true,
        disabled_reason: nil,
        charges_enabled: true,
        payouts_enabled: true,
        default_currency: "jpy"
      }

      assert MeetingPayments.connect_display_state(account) == :unsupported_currency
    end

    test "maps a submitted-but-not-yet-enabled account to :pending_review" do
      account = %{
        deleted_at: nil,
        details_submitted: true,
        disabled_reason: nil,
        charges_enabled: false,
        payouts_enabled: false
      }

      assert MeetingPayments.connect_display_state(account) == :pending_review
    end
  end

  describe "refund_owed_cents/1" do
    test "counts pending refunds as still owed" do
      payment =
        build(:paid_booking_payment,
          amount_cents: 5000,
          refunded_amount_cents: 1000,
          pending_refund_cents: 2500
        )

      assert MeetingPayments.refund_owed_cents(payment) == 4000
    end

    test "is zero once the whole amount is refunded" do
      payment =
        build(:paid_booking_payment,
          status: :refunded,
          amount_cents: 5000,
          refunded_amount_cents: 5000
        )

      assert MeetingPayments.refund_owed_cents(payment) == 0
    end
  end

  describe "refundable_ignoring_pending?/1" do
    test "holds when pending refunds take up the whole balance" do
      payment =
        build(:paid_booking_payment, amount_cents: 5000, pending_refund_cents: 5000)

      refute MeetingPayments.refundable?(payment)
      assert MeetingPayments.refundable_ignoring_pending?(payment)
    end

    test "does not hold past the refund window" do
      payment =
        build(:paid_booking_payment,
          amount_cents: 5000,
          pending_refund_cents: 5000,
          paid_at: DateTime.add(DateTime.utc_now(:second), -61, :day)
        )

      refute MeetingPayments.refundable_ignoring_pending?(payment)
    end

    test "does not hold once everything is refunded" do
      payment =
        build(:paid_booking_payment,
          status: :refunded,
          amount_cents: 5000,
          refunded_amount_cents: 5000
        )

      refute MeetingPayments.refundable_ignoring_pending?(payment)
    end

    test "does not hold for a missing payment" do
      refute MeetingPayments.refundable_ignoring_pending?(nil)
    end
  end
end
