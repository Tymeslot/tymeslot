defmodule Tymeslot.MeetingTypes.FormValidationSeriesTest do
  use Tymeslot.DataCase, async: true

  @moduletag :meeting_types

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.MeetingTypes.FormValidation
  alias Tymeslot.MeetingTypes.MeetingTypeSchema

  defmodule DenyChecker do
    @behaviour Tymeslot.Features.CheckerBehaviour
    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :recurring_bookings_allowed), do: {:error, :insufficient_plan}
    def check_access(_user_id, _feature), do: :ok
  end

  defmodule FailingChecker do
    @behaviour Tymeslot.Features.CheckerBehaviour
    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :recurring_bookings_allowed), do: raise("down")
    def check_access(_user_id, _feature), do: :ok
  end

  setup do
    with_scoped_config(:tymeslot, feature_access_checker: DenyChecker)
    %{user: insert(:user)}
  end

  test "enabling a series without access is refused", %{user: user} do
    assert {:error, :recurring_bookings_not_allowed} =
             FormValidation.check(user.id, %{series_mode: :flexible}, %MeetingTypeSchema{})

    assert {:error, :recurring_bookings_not_allowed} =
             FormValidation.check(user.id, %{series_mode: :recurring})
  end

  test "editing an enabled series without access is allowed", %{user: user} do
    assert :ok =
             FormValidation.check(user.id, %{series_mode: :recurring}, %MeetingTypeSchema{
               series_mode: :flexible
             })
  end

  test "disabling a series without access is allowed", %{user: user} do
    assert :ok =
             FormValidation.check(user.id, %{series_mode: nil}, %MeetingTypeSchema{
               series_mode: :recurring
             })
  end

  test "choosing a package needs no recurring bookings access", %{user: user} do
    assert :ok = FormValidation.check(user.id, %{series_mode: :package})

    for {mode, stored} <- [{:package, :flexible}, {nil, :package}] do
      assert :ok =
               FormValidation.check(user.id, %{series_mode: mode}, %MeetingTypeSchema{
                 series_mode: stored
               })
    end
  end

  test "turning a package into another series is refused without access", %{user: user} do
    for mode <- [:flexible, :recurring] do
      assert {:error, :recurring_bookings_not_allowed} =
               FormValidation.check(user.id, %{series_mode: mode}, %MeetingTypeSchema{
                 series_mode: :package
               })
    end
  end

  test "a write that does not touch the series is allowed", %{user: user} do
    assert :ok = FormValidation.check(user.id, %{name: "Intro"})
  end

  test "a checker failure passes through", %{user: user} do
    with_scoped_config(:tymeslot, feature_access_checker: FailingChecker)

    assert {:error, :feature_access_checker_failed} =
             FormValidation.check(user.id, %{series_mode: :flexible})
  end
end
