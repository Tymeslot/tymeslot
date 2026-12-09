defmodule Mix.Tasks.Tymeslot.DemoteAdminTest do
  use Tymeslot.DataCase, async: true

  @moduletag :auth

  import ExUnit.CaptureIO
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Mix.Tasks.Tymeslot.DemoteAdmin
  alias Tymeslot.Repo

  setup do
    with_scoped_config(:tymeslot, :enable_admin_ui, true)
  end

  describe "run/1" do
    test "raises Mix.Error with usage message when no arguments are given" do
      assert_raise Mix.Error, ~r/Usage:/, fn ->
        DemoteAdmin.run([])
      end
    end

    test "raises Mix.Error with 'no user found' message for unknown email" do
      assert_raise Mix.Error, ~r/No user found/, fn ->
        capture_io(fn ->
          DemoteAdmin.run(["nobody@example.com"])
        end)
      end
    end

    test "demotes the admin user" do
      admin = insert(:user, is_admin: true)
      insert(:user, is_admin: true)

      capture_io(fn ->
        DemoteAdmin.run([admin.email])
      end)

      refute Repo.reload!(admin).is_admin
    end

    test "refuses to demote the only remaining admin without --force" do
      admin = insert(:user, is_admin: true)

      assert_raise Mix.Error, ~r/No other admin can sign in/, fn ->
        capture_io(fn ->
          DemoteAdmin.run([admin.email])
        end)
      end

      assert Repo.reload!(admin).is_admin
    end

    test "demotes the only remaining admin when --force is passed" do
      admin = insert(:user, is_admin: true)

      capture_io(fn ->
        DemoteAdmin.run(["--force", admin.email])
      end)

      refute Repo.reload!(admin).is_admin
    end
  end
end
