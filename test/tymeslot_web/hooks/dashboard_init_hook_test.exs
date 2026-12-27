defmodule TymeslotWeb.Hooks.DashboardInitHookTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :utils

  import Tymeslot.Factory
  import TymeslotWeb.Test.SocketHelpers

  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.ProfileSchema
  alias Tymeslot.Repo
  alias Tymeslot.Test.TelemetryCapture
  alias TymeslotWeb.Hooks.DashboardInitHook

  describe "on_mount/4" do
    test "continues when user is not present (handled by auth hooks)" do
      socket = build_socket(%{}, connected: true)
      assert {:cont, ^socket} = DashboardInitHook.on_mount(:default, %{}, %{}, socket)
    end

    test "redirects to onboarding if onboarding is not completed" do
      user = insert(:user, onboarding_completed_at: nil)
      socket = build_socket(%{current_user: user}, connected: true)

      assert {:halt, socket} = DashboardInitHook.on_mount(:default, %{}, %{}, socket)
      assert socket.redirected == {:redirect, %{to: "/onboarding", status: 302}}
    end

    test "carries the campaign tags of the link that was opened on to onboarding" do
      user = insert(:user, onboarding_completed_at: nil)
      socket = build_socket(%{current_user: user}, connected: true)
      params = %{"utm_source" => "email", "utm_campaign" => "welcome", "tab" => "calendars"}

      assert {:halt, socket} = DashboardInitHook.on_mount(:default, params, %{}, socket)

      assert {:redirect, %{to: "/onboarding?" <> query}} = socket.redirected
      assert URI.decode_query(query) == %{"utm_source" => "email", "utm_campaign" => "welcome"}
    end

    test "assigns profile and integration status when onboarding is completed" do
      user = insert(:user, onboarding_completed_at: DateTime.utc_now())
      profile = insert(:profile, user: user)
      socket = build_socket(%{current_user: user}, connected: true)

      assert {:cont, updated_socket} = DashboardInitHook.on_mount(:default, %{}, %{}, socket)
      assert updated_socket.assigns.profile.id == profile.id
      assert Map.has_key?(updated_socket.assigns, :integration_status)
      assert updated_socket.assigns.saving == false
    end

    @tag :capture_log
    test "reads the integration status again when the first read does not answer in time" do
      user = insert(:user, onboarding_completed_at: DateTime.utc_now())
      insert(:profile, user: user)
      insert(:meeting_type, user: user, is_active: true)
      socket = build_socket(%{current_user: user}, connected: true)
      test = self()

      # Holds the concurrent read, which the hook gives up on; the read it then
      # makes itself, in this process, is left alone.
      TelemetryCapture.attach_handler([[:tymeslot, :repo, :query]], fn _event, _sizes, metadata ->
        if self() != test and metadata.source == "meeting_types", do: Process.sleep(:infinity)
      end)

      assert {:cont, updated_socket} = DashboardInitHook.on_mount(:default, %{}, %{}, socket)
      assert updated_socket.assigns.integration_status.has_meeting_types
    end

    test "creates a missing profile rather than assigning an unsaved one" do
      user = insert(:user, onboarding_completed_at: DateTime.utc_now())
      # No profile inserted
      socket = build_socket(%{current_user: user}, connected: true)

      assert {:cont, updated_socket} = DashboardInitHook.on_mount(:default, %{}, %{}, socket)

      assert %ProfileSchema{id: id, user_id: user_id} = updated_socket.assigns.profile
      assert user_id == user.id
      assert Profiles.get_profile(user.id).id == id
    end

    test "sends the visitor back to sign-in when the account was deleted meanwhile" do
      user = insert(:user, onboarding_completed_at: DateTime.utc_now())
      Repo.delete!(user)

      for socket <- [
            build_socket(%{current_user: user}, connected: true),
            build_socket(%{current_user: user}, connected: false)
          ] do
        assert {:halt, halted} = DashboardInitHook.on_mount(:default, %{}, %{}, socket)
        assert halted.redirected == {:redirect, %{to: "/auth/login", status: 302}}
      end
    end
  end
end
