defmodule Tymeslot.MeetingTypes.RedirectAccessTest do
  use Tymeslot.DataCase, async: true

  @moduletag :meeting_types

  import ExUnit.CaptureLog
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.MeetingTypes.RedirectAccess

  @type_with_redirect %MeetingTypeSchema{
    user_id: 1,
    name: "Intro",
    redirect_url: "https://example.com/thanks",
    redirect_pass_details: true
  }

  defmodule DenyChecker do
    @behaviour Tymeslot.Features.CheckerBehaviour
    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :booking_redirect_allowed), do: {:error, :insufficient_plan}
    def check_access(_user_id, _feature), do: :ok
  end

  defmodule FailingChecker do
    @behaviour Tymeslot.Features.CheckerBehaviour
    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, _feature), do: raise("checker down")
  end

  test "with access the type is unchanged" do
    assert RedirectAccess.effective(@type_with_redirect) == @type_with_redirect
  end

  test "without access the address goes and no details are passed on" do
    with_scoped_config(:tymeslot, feature_access_checker: DenyChecker)

    assert %{name: "Intro", redirect_url: nil, redirect_pass_details: false} =
             RedirectAccess.effective(@type_with_redirect)

    # Passing details alone (an embed without an address) is gated as well.
    assert %{redirect_pass_details: false} =
             RedirectAccess.effective(%{@type_with_redirect | redirect_url: nil})
  end

  test "a failed check counts as no access" do
    with_scoped_config(:tymeslot, feature_access_checker: FailingChecker)

    log =
      capture_log(fn ->
        assert %{redirect_url: nil, redirect_pass_details: false} =
                 RedirectAccess.effective(@type_with_redirect)
      end)

    assert log =~ "Booking redirect access check failed"
  end

  test "a type with no redirect is not checked, nor is a missing one" do
    with_scoped_config(:tymeslot, feature_access_checker: FailingChecker)
    plain = %MeetingTypeSchema{user_id: 1, name: "Plain"}

    log = capture_log(fn -> assert RedirectAccess.effective(plain) == plain end)

    refute log =~ "Booking redirect access check failed"
    assert RedirectAccess.effective(nil) == nil
  end
end
