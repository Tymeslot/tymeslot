defmodule Tymeslot.MeetingTypes.SeriesAccessTest do
  use Tymeslot.DataCase, async: true

  @moduletag :meeting_types

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Features
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.MeetingTypes.SeriesAccess

  defmodule DenyChecker do
    @behaviour Tymeslot.Features.CheckerBehaviour
    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :recurring_bookings_allowed), do: {:error, :insufficient_plan}
    def check_access(_user_id, _feature), do: :ok
  end

  defmodule FailingChecker do
    @behaviour Tymeslot.Features.CheckerBehaviour
    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :recurring_bookings_allowed), do: raise("checker down")
    def check_access(_user_id, _feature), do: :ok
  end

  defp stored_series(extra \\ %{}) do
    struct!(
      MeetingTypeSchema,
      Map.merge(
        %{
          name: "Course",
          duration_minutes: 30,
          user_id: 1,
          series_mode: :flexible,
          series_interval: 1,
          series_min_occurrences: 2,
          series_max_occurrences: 5
        },
        extra
      )
    )
  end

  test "offered? is true with access, and a single session is allowed only when not required" do
    type = stored_series(%{series_required: true})
    assert SeriesAccess.offered?(type)
    refute SeriesAccess.single_allowed?(type)
    assert SeriesAccess.single_allowed?(%{type | series_required: false})
  end

  test "offer/1 answers both at once" do
    type = stored_series(%{series_required: true})

    assert SeriesAccess.offer(type) == %{offered?: true, single_allowed?: false}

    assert SeriesAccess.offer(%{type | series_required: false}) ==
             %{offered?: true, single_allowed?: true}
  end

  test "a type without a series is never offered and always allows one session" do
    type = %MeetingTypeSchema{user_id: 1}
    refute SeriesAccess.offered?(type)
    assert SeriesAccess.single_allowed?(type)
  end

  test "a type saved with a series and email confirmation is not offered it, and books single sessions" do
    type = stored_series(%{series_required: true, requires_email_verification: true})

    assert SeriesAccess.offer(type) == %{offered?: false, single_allowed?: true}
  end

  test "a paid group type saved with a series is not offered it, and books single sessions" do
    paid_group =
      stored_series(%{series_required: true, payment_required: true, max_participants: 5})

    paid_one_to_one = stored_series(%{payment_required: true, max_participants: 1})

    assert SeriesAccess.offer(paid_group) == %{offered?: false, single_allowed?: true}
    assert SeriesAccess.offered?(paid_one_to_one)
  end

  describe "a package" do
    defp stored_package(extra \\ %{}) do
      struct!(
        MeetingTypeSchema,
        Map.merge(
          %{user_id: 1, series_mode: :package, fixed_dates: true, max_participants: 5},
          extra
        )
      )
    end

    test "is offered to a host without recurring bookings, free or paid, and never as one date" do
      with_scoped_config(:tymeslot, feature_access_checker: DenyChecker)

      for package <- [stored_package(), stored_package(%{payment_required: true})] do
        assert SeriesAccess.offer(package) == %{offered?: true, single_allowed?: false}
      end
    end

    test "never falls back to single dates, even when it is not offered" do
      package = stored_package(%{requires_email_verification: true, series_required: false})

      assert SeriesAccess.offer(package) == %{offered?: false, single_allowed?: false}
      refute SeriesAccess.single_allowed?(package)
    end
  end

  describe "when the checker denies access" do
    test "offered? is false, and the type books single sessions" do
      with_scoped_config(:tymeslot, feature_access_checker: DenyChecker)
      type = stored_series(%{series_required: true})

      refute SeriesAccess.offered?(type)
      assert SeriesAccess.single_allowed?(type)
      assert SeriesAccess.offer(type) == %{offered?: false, single_allowed?: true}
    end

    test "offered? is false when the checker fails" do
      with_scoped_config(:tymeslot, feature_access_checker: FailingChecker)
      refute SeriesAccess.offered?(stored_series())
    end
  end

  test "the gate checks the recurring bookings feature" do
    with_scoped_config(:tymeslot, feature_access_checker: DenyChecker)

    assert {:error, _denied} =
             Features.check_access(1, SeriesAccess.feature())
  end
end
