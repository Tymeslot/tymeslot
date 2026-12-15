defmodule Tymeslot.BrandingTest do
  use ExUnit.Case, async: true

  @moduletag :infrastructure
  @moduletag :unit

  import Mox
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Branding
  alias Tymeslot.Branding.NoBranding
  alias Tymeslot.Branding.PolicyMock

  setup :verify_on_exit!

  describe "show_branding?/1 with branding switched on" do
    setup do
      with_scoped_config(:tymeslot, show_branding: true, branding_policy: PolicyMock)
    end

    test "answers what the policy decides for that user" do
      expect(PolicyMock, :should_show_branding?, 2, &(&1 == 42))

      assert Branding.show_branding?(42)
      refute Branding.show_branding?(7)
    end

    test "never brands an unknown user, nor asks the policy about one" do
      expect(PolicyMock, :should_show_branding?, 0, fn _user_id -> true end)

      refute Branding.show_branding?(nil)
    end

    test "brands nobody where no policy is configured" do
      without_scoped_config(:tymeslot, :branding_policy)

      refute Branding.show_branding?(42)
    end

    test "brands nobody under NoBranding" do
      with_scoped_config(:tymeslot, branding_policy: NoBranding)

      refute Branding.show_branding?(42)
    end
  end

  describe "show_branding?/1 with branding off" do
    setup do
      with_scoped_config(:tymeslot, branding_policy: PolicyMock)
      expect(PolicyMock, :should_show_branding?, 0, fn _user_id -> true end)
      :ok
    end

    test "is false without asking the policy when switched off" do
      with_scoped_config(:tymeslot, show_branding: false)

      refute Branding.show_branding?(42)
    end

    test "is false without asking the policy when never configured" do
      without_scoped_config(:tymeslot, :show_branding)

      refute Branding.show_branding?(42)
    end
  end
end
