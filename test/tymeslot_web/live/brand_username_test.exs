defmodule TymeslotWeb.BrandUsernameTest do
  @moduledoc """
  A host choosing their booking link, in the onboarding wizard or on the
  settings page, cannot take one that passes for a well-known brand, unless
  the instance has turned brand protection off. A brand link the host
  already holds is left alone.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :profiles
  @moduletag :onboarding

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.DashboardTestHelpers
  import TymeslotWeb.OnboardingTestHelpers

  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.Usernames

  setup :verify_on_exit!

  describe "in the onboarding wizard" do
    setup tags do
      Mox.set_mox_from_context(tags)
      {:ok, conn: setup_onboarding_session(tags.conn)}
    end

    test "a brand link is refused, and an ordinary one then goes through", %{conn: conn} do
      {:ok, view, _html, user} = setup_onboarding(conn)

      fill_basic_settings(view, "Anna Nowak", "paypa1-help")
      view |> element("button[phx-click='next_step']") |> render_click()

      assert render(view) =~ "This link is reserved. Try another one."
      assert has_element?(view, "#profile-form")
      refute Profiles.get_profile(user.id).username == "paypa1-help"

      fill_basic_settings(view, "Anna Nowak", "anna-coaching")
      view |> element("button[phx-click='next_step']") |> render_click()

      assert has_element?(view, ".onboarding-provider-cards")
      assert Profiles.get_profile(user.id).username == "anna-coaching"
    end

    test "with brand protection off, a brand link goes through", %{conn: conn} do
      with_scoped_config(:tymeslot, :reserve_brand_usernames, false)
      {:ok, view, _html, user} = setup_onboarding(conn)

      fill_basic_settings(view, "Pay Pal", "paypal")
      view |> element("button[phx-click='next_step']") |> render_click()

      assert has_element?(view, ".onboarding-provider-cards")
      assert Profiles.get_profile(user.id).username == "paypal"
    end
  end

  describe "on the settings page" do
    setup :setup_dashboard_user

    test "a brand joined to an impersonation word is refused", %{conn: conn, profile: profile} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/settings")

      html = submit_username(view, "target-support")

      assert html =~ "This username is reserved"
      refute html =~ "Change your URL to"
      refute Profiles.get_profile(profile.user_id).username == "target-support"
    end

    test "a brand link the host already holds is kept when submitted again",
         %{conn: conn, profile: profile} do
      {:ok, _held} = Usernames.grant(profile, "paypal")
      {:ok, view, _html} = live(conn, ~p"/dashboard/settings")

      html = submit_username(view, "paypal")

      refute html =~ "This username is reserved"
      refute html =~ "Change your URL to"
      assert Profiles.get_profile(profile.user_id).username == "paypal"
    end
  end

  defp submit_username(view, username) do
    view
    |> form("#username-form-container form", %{username: username})
    |> render_submit()
  end
end
