defmodule Tymeslot.MeetingTypes.PaymentAccessTest do
  @moduledoc """
  A paid meeting type is offered to bookers, on the listing and by its
  direct link, only while its host can take payments: a charges-enabled
  Stripe account and a plan that includes payments. Free types are offered
  either way.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :meeting_types
  @moduletag :payments

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.PaymentAccess

  defmodule DenyPaymentsChecker do
    @moduledoc false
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
    insert(:connect_account, user: user, default_currency: "eur", charges_enabled: true)

    paid =
      insert(:meeting_type,
        user: user,
        name: "Paid Consult",
        payment_required: true,
        price_cents: 5000
      )

    free = insert(:meeting_type, user: user, name: "Free Call")

    %{user: user, paid: paid, free: free}
  end

  defp public_ids(user), do: user.id |> MeetingTypes.get_public_meeting_types() |> ids()
  defp ids(types), do: types |> Enum.map(& &1.id) |> Enum.sort()

  test "offers the paid type while the host can take payments",
       %{user: user, paid: paid, free: free} do
    assert public_ids(user) == ids([paid, free])
    assert MeetingTypes.find_by_slug(user.id, "paid-consult").id == paid.id
  end

  test "leaves the paid type out once the host's plan stops including payments",
       %{user: user, free: free} do
    with_scoped_config(:tymeslot, :feature_access_checker, DenyPaymentsChecker)

    assert public_ids(user) == [free.id]
    assert MeetingTypes.find_by_slug(user.id, "paid-consult") == nil
    assert MeetingTypes.find_by_slug(user.id, "free-call").id == free.id
  end

  describe "why the host cannot sell a type" do
    test "nothing stands in the way while they can take payments", ctx do
      assert PaymentAccess.host_access([ctx.paid], ctx.user.id) == :ok
      assert PaymentAccess.refusal(ctx.paid, :ok) == nil
    end

    test "is the plan, whether or not the account is connected", ctx do
      with_scoped_config(:tymeslot, :feature_access_checker, DenyPaymentsChecker)

      assert {:error, :insufficient_plan} =
               access = PaymentAccess.host_access([ctx.paid, ctx.free], ctx.user.id)

      assert PaymentAccess.refusal(ctx.paid, access) == :insufficient_plan
      assert PaymentAccess.refusal(ctx.free, access) == nil

      disconnected = insert(:meeting_type, payment_required: true, price_cents: 5000)

      assert PaymentAccess.host_access([disconnected], disconnected.user_id) ==
               {:error, :insufficient_plan}
    end

    test "is the account, when only that cannot take charges" do
      disconnected = insert(:meeting_type, payment_required: true, price_cents: 5000)

      assert PaymentAccess.host_access([disconnected], disconnected.user_id) ==
               {:error, :stripe_required}
    end

    test "is not asked of a host without a paid type", ctx do
      with_scoped_config(:tymeslot, :feature_access_checker, DenyPaymentsChecker)

      assert PaymentAccess.host_access([ctx.free], ctx.user.id) == :ok
    end
  end
end
