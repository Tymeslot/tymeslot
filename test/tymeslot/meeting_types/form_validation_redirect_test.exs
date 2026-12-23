defmodule Tymeslot.MeetingTypes.FormValidationRedirectTest do
  use Tymeslot.DataCase, async: true

  @moduletag :meeting_types

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.MeetingTypes.FormValidation
  alias Tymeslot.MeetingTypes.MeetingTypeSchema

  @url "https://example.com/thanks"
  @stored %MeetingTypeSchema{redirect_url: @url, redirect_pass_details: true}

  defmodule DenyChecker do
    @behaviour Tymeslot.Features.CheckerBehaviour
    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :booking_redirect_allowed), do: {:error, :insufficient_plan}
    def check_access(_user_id, _feature), do: :ok
  end

  defmodule FailingChecker do
    @behaviour Tymeslot.Features.CheckerBehaviour
    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :booking_redirect_allowed), do: raise("down")
    def check_access(_user_id, _feature), do: :ok
  end

  setup do
    with_scoped_config(:tymeslot, feature_access_checker: DenyChecker)
    %{user: insert(:user)}
  end

  test "setting an address without access is refused, on a new type and a stored one",
       %{user: user} do
    assert {:error, :booking_redirect_not_allowed} =
             FormValidation.check(user.id, %{redirect_url: @url})

    assert {:error, :booking_redirect_not_allowed} =
             FormValidation.check(user.id, %{redirect_url: @url}, %MeetingTypeSchema{})
  end

  test "changing the stored address without access is refused", %{user: user} do
    assert {:error, :booking_redirect_not_allowed} =
             FormValidation.check(user.id, %{redirect_url: "https://example.com/new"}, @stored)
  end

  test "starting to pass details without access is refused", %{user: user} do
    assert {:error, :booking_redirect_not_allowed} =
             FormValidation.check(user.id, %{redirect_pass_details: true}, %MeetingTypeSchema{})
  end

  test "keeping what is stored is allowed", %{user: user} do
    assert :ok =
             FormValidation.check(
               user.id,
               %{redirect_url: " #{@url} ", redirect_pass_details: true},
               @stored
             )
  end

  test "removing the redirect is allowed", %{user: user} do
    assert :ok =
             FormValidation.check(
               user.id,
               %{redirect_url: "", redirect_pass_details: false},
               @stored
             )
  end

  test "a type without a redirect is saved as before", %{user: user} do
    assert :ok = FormValidation.check(user.id, %{redirect_url: "", redirect_pass_details: false})
  end

  test "a checker failure passes through", %{user: user} do
    with_scoped_config(:tymeslot, feature_access_checker: FailingChecker)

    assert {:error, :feature_access_checker_failed} =
             FormValidation.check(user.id, %{redirect_url: @url})
  end
end
