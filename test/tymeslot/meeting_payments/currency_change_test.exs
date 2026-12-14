defmodule Tymeslot.MeetingPayments.CurrencyChangeTest do
  use Tymeslot.DataCase, async: true

  @moduletag :payments

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.MeetingPayments
  alias Tymeslot.MeetingPayments.ConnectAccountQueries
  alias Tymeslot.MeetingTypes.MeetingTypeQueries

  defmodule LapsedPlanChecker do
    @behaviour Tymeslot.Features.CheckerBehaviour
    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :meeting_payments), do: {:error, :insufficient_plan}
    def check_access(_user_id, _feature), do: :ok
  end

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      meeting_payments_enabled: true
    )

    user = insert(:user)
    account = insert(:connect_account, user: user, default_currency: "eur", charges_enabled: true)
    paid = insert(:meeting_type, user: user, payment_required: true, price_cents: 5000)

    %{user: user, account: account, paid: paid}
  end

  defp currency_of(user), do: ConnectAccountQueries.live_for_user(user.id).default_currency

  defp price_of(meeting_type),
    do: MeetingTypeQueries.get_meeting_type!(meeting_type.id).price_cents

  describe "change_default_currency/2" do
    test "switches the currency and resets the host's paid prices", ctx do
      assert {:ok, :reset} = MeetingPayments.change_default_currency(ctx.account, "gbp")

      assert currency_of(ctx.user) == "gbp"
      assert price_of(ctx.paid) == nil
    end

    test "leaves everything alone when the currency is already the account's", ctx do
      assert {:ok, :unchanged} = MeetingPayments.change_default_currency(ctx.account, "eur")

      assert price_of(ctx.paid) == 5000
    end

    test "refuses a currency outside the allowlist", ctx do
      assert {:error, :unsupported_currency} =
               MeetingPayments.change_default_currency(ctx.account, "jpy")

      assert currency_of(ctx.user) == "eur"
      assert price_of(ctx.paid) == 5000
    end

    test "refuses while a seat checkout is open on a confirmed group meeting", ctx do
      meeting = insert(:group_meeting, organizer_user_id: ctx.user.id, status: :confirmed)
      hold = insert(:seat_hold, meeting: meeting)

      insert(:booking_payment,
        meeting: meeting,
        seat_hold_id: hold.id,
        seat_payment: true,
        host_user_id: ctx.user.id,
        status: :pending
      )

      assert {:error, :pending_payments_exist} =
               MeetingPayments.change_default_currency(ctx.account, "gbp")

      assert currency_of(ctx.user) == "eur"
      assert price_of(ctx.paid) == 5000
    end

    test "a settled seat payment does not hold a currency change back", ctx do
      meeting = insert(:group_meeting, organizer_user_id: ctx.user.id, status: :confirmed)
      hold = insert(:seat_hold, meeting: meeting)

      insert(:booking_payment,
        meeting: meeting,
        seat_hold_id: hold.id,
        seat_payment: true,
        host_user_id: ctx.user.id,
        status: :paid
      )

      assert {:ok, :reset} = MeetingPayments.change_default_currency(ctx.account, "gbp")
    end

    test "refuses while a booking awaits payment, so its price keeps its currency", ctx do
      insert(:meeting, organizer_user_id: ctx.user.id, status: :awaiting_payment)

      assert {:error, :pending_payments_exist} =
               MeetingPayments.change_default_currency(ctx.account, "gbp")

      assert currency_of(ctx.user) == "eur"
      assert price_of(ctx.paid) == 5000
    end

    # A host whose plan lapsed keeps the account to settle what they owe;
    # a currency change would reset their prices.
    test "refuses a host who may no longer use meeting payments", ctx do
      with_scoped_config(:tymeslot, :feature_access_checker, LapsedPlanChecker)

      assert {:error, :insufficient_plan} =
               MeetingPayments.change_default_currency(ctx.account, "gbp")

      assert currency_of(ctx.user) == "eur"
      assert price_of(ctx.paid) == 5000
    end

    test "refuses a host whose operator switched meeting payments off", ctx do
      with_scoped_config(:tymeslot, :meeting_payments_enabled, false)

      assert {:error, :feature_disabled} =
               MeetingPayments.change_default_currency(ctx.account, "gbp")

      assert price_of(ctx.paid) == 5000
    end

    test "reads the account as it is now, not the copy the caller holds", ctx do
      # The dashboard holds the account it loaded; a change made since (in
      # another tab, say) is what the comparison must see.
      {:ok, _changed} = MeetingPayments.change_default_currency(ctx.account, "gbp")

      assert {:ok, :unchanged} = MeetingPayments.change_default_currency(ctx.account, "gbp")
    end
  end
end
