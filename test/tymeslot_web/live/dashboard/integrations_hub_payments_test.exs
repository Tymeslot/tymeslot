defmodule TymeslotWeb.Dashboard.IntegrationsHubPaymentsTest do
  use TymeslotWeb.LiveCase, async: true

  @moduletag :payments

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.MeetingPayments
  alias Tymeslot.MeetingTypes

  @ready_account [
    default_currency: "eur",
    details_submitted: true,
    charges_enabled: true,
    payouts_enabled: true
  ]

  @bookings_will_fail "New paid bookings will fail until you reconnect."
  @cannot_reconnect "you cannot connect Stripe again until meeting payments are available to you"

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

  # Losing access stops new payments, not the refunds the host owes: a
  # Connect account or an outstanding refund keeps the tab, with only what
  # settles payments already taken.
  describe "when payments access is denied but the host has payments to settle" do
    setup do: set_payments_enabled(false)

    test "keeps the Payments tab for a host with a Connect account", %{conn: conn, user: user} do
      insert(:connect_account, [user: user] ++ @ready_account)

      {:ok, _view, html} = live(conn, ~p"/dashboard/integrations")

      assert html =~ ~s(href="/dashboard/integrations?tab=payments")
    end

    test "offers the payments, refunds and disconnect, and nothing that takes a payment",
         %{conn: conn, user: user} do
      insert(:connect_account, [user: user] ++ @ready_account)

      payment =
        insert(:paid_booking_payment,
          host_user_id: user.id,
          attendee_email: "owed@example.com",
          meeting: insert(:cancelled_meeting, cancelled_at: DateTime.utc_now(:second))
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=payments")

      assert has_element?(view, "#payments-settle-only", "Meeting payments are not enabled")
      assert has_element?(view, "#payments-settle-only", "You can still refund the payments")
      assert has_element?(view, "[data-testid='payments-table']", "owed@example.com")
      assert has_element?(view, "#outstanding-refunds button[phx-value-id='#{payment.id}']")
      assert has_element?(view, "button[phx-click='open_disconnect_modal']")

      refute has_element?(view, "button[phx-click='change_currency']")
      refute has_element?(view, "#stripe-connect")
      refute has_element?(view, "#stripe-connect-start")
      refute render(view) =~ "Total received"
    end

    # Each of these only stands between the host and taking payments.
    for {state, attrs, message} <- [
          {"incomplete", [details_submitted: false], "Finish connecting Stripe"},
          {"pending review", [details_submitted: true], "Stripe is still reviewing"},
          {"unsupported currency",
           [
             default_currency: "jpy",
             details_submitted: true,
             charges_enabled: true,
             payouts_enabled: true
           ], "currency is not supported"}
        ] do
      test "raises no attention for an account that is #{state}", %{conn: conn, user: user} do
        insert(:connect_account, [user: user] ++ unquote(attrs))

        {:ok, _view, html} = live(conn, ~p"/dashboard/integrations?tab=payments")

        refute html =~ unquote(message)
        refute html =~ "needs attention"
      end
    end

    # A restricted account can block the refunds the host still owes.
    test "raises a restricted account, with the error severity dot", %{conn: conn, user: user} do
      insert(:connect_account,
        user: user,
        details_submitted: true,
        disabled_reason: "requirements.past_due"
      )

      {:ok, view, html} = live(conn, ~p"/dashboard/integrations?tab=payments")

      assert html =~ "1 connection needs attention - Your Stripe account is restricted."
      assert html =~ "bg-red-500"
      assert has_element?(view, "#payments-settle-only")
    end

    test "refuses a currency change sent to the screen", %{conn: conn, user: user} do
      insert(:connect_account, [user: user] ++ @ready_account)
      paid = insert(:meeting_type, user: user, payment_required: true, price_cents: 5000)

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=payments")

      view
      |> with_target("#payments-settings")
      |> render_click("change_currency", %{"currency" => "gbp"})

      assert MeetingPayments.account_currency(user.id) == "eur"
      assert MeetingTypes.get_meeting_type(paid.id, user.id).price_cents == 5000
    end

    # They take no paid bookings and cannot connect again, so the full
    # screen's warning about failing bookings is not theirs.
    test "lets the host disconnect Stripe, warning that they cannot reconnect",
         %{conn: conn, user: user} do
      insert(:connect_account, [user: user] ++ @ready_account)

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=payments")

      assert has_element?(view, "#payments-settle-only", @cannot_reconnect)
      refute render(view) =~ @bookings_will_fail

      view |> element("button[phx-click='open_disconnect_modal']") |> render_click()

      assert has_element?(view, "#disconnect-modal", @cannot_reconnect)
      refute has_element?(view, "#disconnect-modal", @bookings_will_fail)

      view
      |> element("#disconnect-modal [data-testid='confirm-disconnect-stripe']")
      |> render_click()

      assert MeetingPayments.get_connect_account_for_user(user.id) == nil
      refute has_element?(view, "#stripe-connect-start")
    end

    # Without onboarding there is nothing to refund from, so the notice
    # offers only the disconnect the screen renders.
    test "offers an account still onboarding only its disconnect", %{conn: conn, user: user} do
      insert(:connect_account, user: user, details_submitted: false)

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=payments")

      assert has_element?(view, "#payments-settle-only", "You can still disconnect Stripe.")
      refute has_element?(view, "#payments-settle-only", "You can still refund")
      refute has_element?(view, "[data-testid='payments-table']")
      assert has_element?(view, "button[phx-click='open_disconnect_modal']")
    end

    test "keeps the tab for refunds owed without an account, pointing at Stripe",
         %{conn: conn, user: user} do
      insert(:paid_booking_payment,
        host_user_id: user.id,
        meeting: insert(:cancelled_meeting, cancelled_at: DateTime.utc_now(:second))
      )

      {:ok, view, html} = live(conn, ~p"/dashboard/integrations?tab=payments")

      assert html =~ ~s(data-tab-panel="payments")
      assert has_element?(view, "#outstanding-refunds", "Refund in Stripe")
      refute has_element?(view, "#payments-settle-only", "You can still refund")
      refute has_element?(view, "#stripe-connect-start")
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
        provider_account_id: "acct_hub_ready",
        charges_enabled: true,
        payouts_enabled: true,
        details_submitted: true
      )

      {:ok, _view, html} = live(conn, ~p"/dashboard/integrations?tab=payments")

      assert html =~ "Connected and ready"
      assert html =~ "Recent payments"
      assert html =~ @bookings_will_fail
    end

    test "shows the restricted-account banner with the error severity dot",
         %{conn: conn, user: user} do
      insert(:connect_account,
        user: user,
        provider_account_id: "acct_hub_restricted",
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
        provider_account_id: "acct_hub_jpy",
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
        provider_account_id: "acct_hub_pending",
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
