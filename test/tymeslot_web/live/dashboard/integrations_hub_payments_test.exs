defmodule TymeslotWeb.Dashboard.IntegrationsHubPaymentsTest do
  use TymeslotWeb.LiveCase, async: true

  @moduletag :payments

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  setup :setup_dashboard_user

  setup do
    # Force the Core default checker so the runtime feature flag is honoured
    # regardless of whether the SaaS overlay is configured.
    with_scoped_config(:tymeslot, :feature_access_checker, Tymeslot.Features.DefaultAccessChecker)
  end

  defp set_payments_enabled(enabled?) do
    with_scoped_config(:tymeslot, :meeting_payments_enabled, enabled?)
  end

  describe "when payments access is denied" do
    setup do: set_payments_enabled(false)

    test "does not render the Payments tab link", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dashboard/integrations")

      refute html =~ ~s(href="/dashboard/integrations?tab=payments")
    end

    test "falls back to calendars when ?tab=payments is requested", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dashboard/integrations?tab=payments")

      assert html =~ ~s(data-tab-panel="calendars")
      refute html =~ ~s(data-tab-panel="payments")
    end
  end

  describe "when payments access is allowed" do
    setup do: set_payments_enabled(true)

    test "renders the Payments tab link", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dashboard/integrations")

      assert html =~ ~s(href="/dashboard/integrations?tab=payments")
    end

    test "shows the Connect Stripe CTA when no connect account exists", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dashboard/integrations?tab=payments")

      assert html =~ ~s(data-tab-panel="payments")
      assert html =~ "Connect Stripe"
    end

    test "shows the connected operations UI for a ready connect account",
         %{conn: conn, user: user} do
      insert(:connect_account,
        user: user,
        stripe_account_id: "acct_hub_ready",
        charges_enabled: true,
        payouts_enabled: true,
        details_submitted: true
      )

      {:ok, _view, html} = live(conn, ~p"/dashboard/integrations?tab=payments")

      assert html =~ "Connected and ready"
      assert html =~ "Recent payments"
    end

    test "shows the restricted-account banner with the error severity dot",
         %{conn: conn, user: user} do
      insert(:connect_account,
        user: user,
        stripe_account_id: "acct_hub_restricted",
        details_submitted: true,
        disabled_reason: "requirements.past_due"
      )

      {:ok, _view, html} = live(conn, ~p"/dashboard/integrations?tab=payments")

      assert html =~ "Your Stripe account is restricted."
      assert html =~ "bg-red-500"
    end

    test "shows the unsupported-currency banner for an account checkout cannot charge",
         %{conn: conn, user: user} do
      # Inserted directly: the changeset would refuse the currency now.
      insert(:connect_account,
        user: user,
        stripe_account_id: "acct_hub_jpy",
        default_currency: "jpy",
        details_submitted: true,
        charges_enabled: true,
        payouts_enabled: true
      )

      {:ok, _view, html} = live(conn, ~p"/dashboard/integrations?tab=payments")

      assert html =~ "Your Stripe account&#39;s currency is not supported."
      assert html =~ "bg-amber-500"
    end

    test "shows the pending-review banner with the warning severity dot",
         %{conn: conn, user: user} do
      insert(:connect_account,
        user: user,
        stripe_account_id: "acct_hub_pending",
        details_submitted: true,
        charges_enabled: false,
        payouts_enabled: false
      )

      {:ok, _view, html} = live(conn, ~p"/dashboard/integrations?tab=payments")

      assert html =~ "Stripe is still reviewing your account."
      assert html =~ "bg-amber-500"
    end
  end
end
