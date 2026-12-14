defmodule Tymeslot.MeetingTypes.FormValidationTest do
  @moduledoc """
  A paid group type needs both plan gates, each checked on its own: group
  bookings (`:group_bookings_allowed`) and meeting payments
  (`:meeting_payments`).
  """

  use Tymeslot.DataCase, async: true

  @moduletag :meeting_types

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.MeetingTypes.FormValidation

  defmodule NoGroupChecker do
    @behaviour Tymeslot.Features.CheckerBehaviour
    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :group_bookings_allowed), do: {:error, :insufficient_plan}
    def check_access(_user_id, _feature), do: :ok
  end

  defmodule NoPaymentsChecker do
    @behaviour Tymeslot.Features.CheckerBehaviour
    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :meeting_payments), do: {:error, :insufficient_plan}
    def check_access(_user_id, _feature), do: :ok
  end

  @paid_group %{max_participants: 8, payment_required: true, price_cents: 2500}

  test "a paid group type needs the group gate" do
    with_scoped_config(:tymeslot, feature_access_checker: NoGroupChecker)

    assert {:error, :group_bookings_not_allowed} =
             FormValidation.check(insert(:user).id, @paid_group)
  end

  test "a paid group type needs the payments gate" do
    with_scoped_config(:tymeslot, feature_access_checker: NoPaymentsChecker)

    assert {:error, :meeting_payments_not_allowed} =
             FormValidation.check(insert(:user).id, @paid_group)
  end

  describe "a refused paid type or question list" do
    defmodule RefusingChecker do
      @behaviour Tymeslot.Features.CheckerBehaviour
      @impl Tymeslot.Features.CheckerBehaviour
      def check_access(_user_id, feature)
          when feature in [:meeting_payments, :custom_questions_allowed],
          do: {:error, Process.get({__MODULE__, :reason})}

      def check_access(_user_id, _feature), do: :ok
    end

    @paid %{payment_required: true, price_cents: 2500}
    @questions %{custom_fields: [%{"id" => "f1", "type" => "short_text", "label" => "Company"}]}

    setup do
      with_scoped_config(:tymeslot, feature_access_checker: RefusingChecker)
      %{user_id: insert(:user).id}
    end

    defp refuse_with(reason), do: Process.put({RefusingChecker, :reason}, reason)

    test "names the feature a plan refusal was about", %{user_id: user_id} do
      refuse_with(:insufficient_plan)

      assert FormValidation.check(user_id, @paid) == {:error, :meeting_payments_not_allowed}
      assert FormValidation.check(user_id, @questions) == {:error, :custom_questions_not_allowed}
    end

    test "names payments switched off for everyone apart from a plan refusal", %{
      user_id: user_id
    } do
      refuse_with(:feature_disabled)

      assert FormValidation.check(user_id, @paid) == {:error, :meeting_payments_disabled}
      assert FormValidation.check(user_id, @questions) == {:error, :feature_disabled}
    end

    test "keeps a check that could not be made as it is", %{user_id: user_id} do
      refuse_with(:feature_access_checker_failed)

      assert FormValidation.check(user_id, @paid) == {:error, :feature_access_checker_failed}
      assert FormValidation.check(user_id, @questions) == {:error, :feature_access_checker_failed}
    end

    test "lets a paid type through while only the Stripe account is missing", %{user_id: user_id} do
      refuse_with(:stripe_required)

      assert FormValidation.check(user_id, @paid) == :ok
    end
  end
end
