defmodule TymeslotWeb.Dashboard.PaymentsSettingsTest do
  use TymeslotWeb.ConnCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :database
  @moduletag :payments
  @moduletag sync: :app_env

  import Phoenix.LiveViewTest
  import Tymeslot.AuthTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.ConnectAccountQueries
  alias Tymeslot.MeetingPayments.Workers.ResyncConnectAccount
  alias Tymeslot.MeetingTypes.MeetingTypeQueries
  alias Tymeslot.StripeConnectTestHelpers
  alias Tymeslot.StripeStub
  alias Tymeslot.StripeStubResponses

  defp oauth_incomplete_account(user, stripe_account_id) do
    insert(:connect_account,
      user: user,
      stripe_account_id: stripe_account_id,
      oauth_connected_at: DateTime.utc_now(:second),
      charges_enabled: false,
      payouts_enabled: false,
      details_submitted: false
    )
  end

  defp create_onboarded_user do
    user = insert(:user, onboarding_completed_at: DateTime.utc_now(:second))
    insert(:profile, user: user)
    user
  end

  setup do
    # Force the Core default checker so the runtime feature flag is
    # honoured regardless of whether the SaaS overlay is configured.
    previous_checker = Application.get_env(:tymeslot, :feature_access_checker)

    Application.put_env(
      :tymeslot,
      :feature_access_checker,
      Tymeslot.Features.DefaultAccessChecker
    )

    on_exit(fn ->
      if previous_checker do
        Application.put_env(:tymeslot, :feature_access_checker, previous_checker)
      else
        Application.delete_env(:tymeslot, :feature_access_checker)
      end
    end)

    :ok
  end

  defp enable_payments do
    previous = Application.get_env(:tymeslot, :meeting_payments_enabled)
    Application.put_env(:tymeslot, :meeting_payments_enabled, true)
    on_exit(fn -> Application.put_env(:tymeslot, :meeting_payments_enabled, previous) end)
    :ok
  end

  describe "/dashboard/payments — when feature disabled" do
    setup do
      previous = Application.get_env(:tymeslot, :meeting_payments_enabled)
      Application.put_env(:tymeslot, :meeting_payments_enabled, false)
      on_exit(fn -> Application.put_env(:tymeslot, :meeting_payments_enabled, previous) end)
      :ok
    end

    test "keeps the payments tab hidden inside the hub", %{conn: conn} do
      user = create_onboarded_user()
      conn = log_in_user(conn, user)

      # The hub falls back to the calendars tab when payments access is denied,
      # so the Stripe CTA never renders for a feature-disabled host.
      {:ok, _view, html} = live(conn, "/dashboard/integrations?tab=payments")

      refute html =~ "Connect Stripe"
    end

    test "the sidebar exposes the merged integrations entry, not a payments link",
         %{conn: conn} do
      user = create_onboarded_user()
      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/dashboard")

      refute html =~ "payments-nav-link"
      assert html =~ "/dashboard/integrations"
    end
  end

  describe "/dashboard/payments — when feature enabled" do
    setup do: enable_payments()

    test "surfaces the payments tab in the hub", %{conn: conn} do
      user = create_onboarded_user()
      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/dashboard/integrations")

      assert html =~ "/dashboard/integrations?tab=payments"
    end

    test "renders inside the dashboard shell with the sidebar", %{conn: conn} do
      user = create_onboarded_user()
      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/dashboard/integrations?tab=payments")

      assert html =~ "dashboard-sidebar"
      assert html =~ "Connect Stripe"
    end

    test "renders Connect Stripe CTA when no Stripe account", %{conn: conn} do
      user = create_onboarded_user()
      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/dashboard/integrations?tab=payments")
      assert html =~ "Connect Stripe"
    end
  end

  describe "/dashboard/payments — with active Stripe account" do
    setup do: enable_payments()

    # The status banner's full state machine (green / amber / red / not-connected)
    # is unit-tested in
    # `TymeslotWeb.Dashboard.PaymentsSettings.StatusCardTest`. This test only
    # proves the connected account is wired through to the rendered banner and
    # the payments section.
    test "renders the connected status banner for an active account", %{conn: conn} do
      user = create_onboarded_user()

      insert(:connect_account,
        user: user,
        stripe_account_id: "acct_green",
        charges_enabled: true,
        payouts_enabled: true,
        details_submitted: true
      )

      conn = log_in_user(conn, user)
      {:ok, _view, html} = live(conn, "/dashboard/integrations?tab=payments")

      assert html =~ "Connected and ready"
      assert html =~ "Recent payments"
    end

    test "enqueues a Stripe resync when the host returns from onboarding", %{conn: conn} do
      user = create_onboarded_user()

      insert(:connect_account,
        user: user,
        stripe_account_id: "acct_return",
        charges_enabled: false,
        payouts_enabled: false,
        details_submitted: false
      )

      conn = log_in_user(conn, user)

      {:ok, _view, _html} = live(conn, "/dashboard/integrations?tab=payments&return=1")

      assert_enqueued(
        worker: ResyncConnectAccount,
        args: %{stripe_account_id: "acct_return"}
      )
    end

    test "enqueues a Stripe resync when the host returns via refresh URL", %{conn: conn} do
      user = create_onboarded_user()

      insert(:connect_account,
        user: user,
        stripe_account_id: "acct_refresh",
        charges_enabled: false,
        payouts_enabled: false,
        details_submitted: false
      )

      conn = log_in_user(conn, user)

      {:ok, _view, _html} = live(conn, "/dashboard/integrations?tab=payments&refresh=1")

      assert_enqueued(
        worker: ResyncConnectAccount,
        args: %{stripe_account_id: "acct_refresh"}
      )
    end

    test "does not enqueue a Stripe resync without return/refresh params", %{conn: conn} do
      user = create_onboarded_user()

      insert(:connect_account,
        user: user,
        stripe_account_id: "acct_quiet",
        charges_enabled: true,
        payouts_enabled: true,
        details_submitted: true
      )

      conn = log_in_user(conn, user)
      {:ok, _view, _html} = live(conn, "/dashboard/integrations?tab=payments")

      refute_enqueued(worker: ResyncConnectAccount)
    end

    test "disconnect button soft-deletes the connect_account", %{conn: conn} do
      user = create_onboarded_user()

      insert(:connect_account,
        user: user,
        stripe_account_id: "acct_disco",
        charges_enabled: true,
        payouts_enabled: true,
        details_submitted: true
      )

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/dashboard/integrations?tab=payments")

      # The disconnect button opens an in-app confirmation modal; the actual
      # disconnect happens from the modal's confirm button.
      view |> element("button[phx-click=open_disconnect_modal]") |> render_click()
      assert has_element?(view, "#disconnect-modal")

      view
      |> element("#disconnect-modal [data-testid='confirm-disconnect-stripe']")
      |> render_click()

      refute ConnectAccountQueries.live_for_user(user.id)
      refute has_element?(view, "#disconnect-modal")
    end

    test "cancelling the disconnect modal keeps the connect_account", %{conn: conn} do
      user = create_onboarded_user()

      insert(:connect_account,
        user: user,
        stripe_account_id: "acct_keep",
        charges_enabled: true,
        payouts_enabled: true,
        details_submitted: true
      )

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/dashboard/integrations?tab=payments")

      view |> element("button[phx-click=open_disconnect_modal]") |> render_click()
      assert has_element?(view, "#disconnect-modal")

      view |> element("#disconnect-modal button", "Cancel") |> render_click()

      refute has_element?(view, "#disconnect-modal")
      assert %{stripe_account_id: "acct_keep"} = ConnectAccountQueries.live_for_user(user.id)
      assert has_element?(view, "button[phx-click=open_disconnect_modal]")
    end

    test "change_currency updates the account currency and resets paid event types", %{conn: conn} do
      user = create_onboarded_user()

      insert(:connect_account,
        user: user,
        stripe_account_id: "acct_currency",
        default_currency: "eur",
        charges_enabled: true,
        payouts_enabled: true,
        details_submitted: true
      )

      paid_mt =
        insert(:meeting_type, user: user, payment_required: true, price_cents: 5000)

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/dashboard/integrations?tab=payments")

      view
      |> element("button[phx-click=change_currency][phx-value-currency=gbp]")
      |> render_click()

      account = ConnectAccountQueries.live_for_user(user.id)
      assert account.default_currency == "gbp"

      reloaded = MeetingTypeQueries.get_meeting_type!(paid_mt.id)
      assert reloaded.payment_required == false
      assert reloaded.price_cents == nil
    end
  end

  describe "/dashboard/payments — incomplete onboarding" do
    setup do: enable_payments()

    test "prompts to finish onboarding and hides the operational sections", %{conn: conn} do
      user = create_onboarded_user()

      insert(:connect_account,
        user: user,
        stripe_account_id: "acct_incomplete",
        charges_enabled: false,
        payouts_enabled: false,
        details_submitted: false
      )

      conn = log_in_user(conn, user)
      {:ok, _view, html} = live(conn, "/dashboard/integrations?tab=payments")

      # The host can resume onboarding rather than landing on a dead-end card.
      assert html =~ "Finish connecting Stripe"
      assert html =~ "Connect your Stripe account"
      assert html =~ ~s(action="/dashboard/payments/connect")

      # The status conflation bug: an unsubmitted account must NOT claim to be
      # under Stripe review.
      refute html =~ "Pending Stripe review"

      # Operational sections are meaningless until onboarding is submitted.
      refute html =~ "Default currency"
      refute html =~ "Recent payments"
    end

    test "a host who cancelled at Stripe sees the plain connect prompt", %{conn: conn} do
      user = create_onboarded_user()
      insert(:connect_account, user: user, stripe_account_id: nil, oauth_nonce: "pending")

      conn = log_in_user(conn, user)
      {:ok, view, html} = live(conn, "/dashboard/integrations?tab=payments")

      assert has_element?(view, "#stripe-connect-form")
      refute has_element?(view, "#stripe-connect-continue-form")
      refute html =~ "Finish connecting Stripe"
      refute html =~ "needs attention"
      refute has_element?(view, "button[phx-click=open_disconnect_modal]")
      refute html =~ "Disconnect your Stripe account"
    end

    test "an OAuth-connected account that is still incomplete is offered a disconnect", %{
      conn: conn
    } do
      user = create_onboarded_user()

      insert(:connect_account,
        user: user,
        stripe_account_id: "acct_oauth_incomplete",
        oauth_connected_at: DateTime.utc_now(:second),
        details_submitted: false
      )

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/dashboard/integrations?tab=payments")

      assert has_element?(view, "button[phx-click=open_disconnect_modal]")
    end

    # A host who finishes in Stripe's own dashboard comes back by no return
    # link, so Check again reads the account from Stripe there and then.
    test "Check again shows an OAuth account Stripe has since enabled as ready", %{conn: conn} do
      user = create_onboarded_user()
      oauth_incomplete_account(user, "acct_check_ready")

      StripeConnectTestHelpers.expect_retrieve("acct_check_ready", %{
        "charges_enabled" => true,
        "payouts_enabled" => true,
        "details_submitted" => true,
        "default_currency" => "eur"
      })

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/dashboard/integrations?tab=payments")

      view |> element("#stripe-connect-check-again") |> render_click()
      # The toast is sent once the task's result is handled, so render again.
      render_async(view, 5_000)
      html = render(view)

      assert html =~ "Connected and ready"
      refute has_element?(view, "#stripe-connect-check-again")

      assert %{charges_enabled: true} =
               ConnectAccountQueries.by_stripe_account_id("acct_check_ready")
    end

    test "Check again says so when Stripe still needs details", %{conn: conn} do
      user = create_onboarded_user()
      oauth_incomplete_account(user, "acct_check_incomplete")
      StripeConnectTestHelpers.expect_retrieve("acct_check_incomplete", %{})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/dashboard/integrations?tab=payments")

      view |> element("#stripe-connect-check-again") |> render_click()
      # The toast is sent once the task's result is handled, so render again.
      render_async(view, 5_000)
      html = render(view)

      assert html =~ "Stripe still needs some details. Finish setup in Stripe, then check again."
      assert has_element?(view, "#stripe-connect-check-again")
    end

    test "Check again reports a Stripe that cannot be reached", %{conn: conn} do
      user = create_onboarded_user()
      oauth_incomplete_account(user, "acct_check_down")
      # A 5xx on a GET is sent 3 times in all.
      StripeStub.expect(:retrieve_account, 3, {:error_fixture, "api_error"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/dashboard/integrations?tab=payments")

      view |> element("#stripe-connect-check-again") |> render_click()
      # The toast is sent once the task's result is handled, so render again.
      render_async(view, 5_000)
      html = render(view)

      assert html =~ "Could not reach Stripe to check your account. Please try again."
      assert html =~ "Finish connecting Stripe"
    end

    test "lets the host disconnect an account that never finished onboarding", %{conn: conn} do
      # An account Stripe closed or rejected can never finish onboarding, so
      # Continue onboarding fails every time; disconnecting is the way out.
      user = create_onboarded_user()

      insert(:connect_account,
        user: user,
        stripe_account_id: "acct_dead",
        charges_enabled: false,
        payouts_enabled: false,
        details_submitted: false
      )

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/dashboard/integrations?tab=payments")

      view |> element("button[phx-click=open_disconnect_modal]") |> render_click()

      view
      |> element("#disconnect-modal [data-testid='confirm-disconnect-stripe']")
      |> render_click()

      refute ConnectAccountQueries.live_for_user(user.id)
      assert has_element?(view, "#stripe-connect-form")
    end
  end

  describe "/dashboard/payments — refund flow" do
    setup do: enable_payments()

    defp paid_payment_for(user, attrs \\ %{}) do
      defaults = %{
        host_user_id: user.id,
        host_email: user.email,
        stripe_account_id: "acct_REFUND"
      }

      insert(:paid_booking_payment, Map.merge(defaults, Map.new(attrs)))
    end

    test "renders refund button for refundable payments only", %{conn: conn} do
      user = create_onboarded_user()

      insert(:connect_account,
        user: user,
        stripe_account_id: "acct_REFUND",
        charges_enabled: true,
        payouts_enabled: true,
        details_submitted: true
      )

      _refundable = paid_payment_for(user)

      _expired =
        paid_payment_for(user, %{
          paid_at: DateTime.add(DateTime.utc_now(:second), -61, :day)
        })

      _pending = paid_payment_for(user, %{status: :pending, paid_at: nil})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/dashboard/integrations?tab=payments")

      buttons = view |> element("table") |> render() |> String.split("Refund") |> length()
      # 1 refund button → 2 segments after split (header text doesn't include "Refund")
      assert buttons == 2
    end

    test "submitting a full refund issues the refund and updates the row", %{conn: conn} do
      user = create_onboarded_user()

      insert(:connect_account,
        user: user,
        stripe_account_id: "acct_REFUND",
        charges_enabled: true,
        payouts_enabled: true,
        details_submitted: true
      )

      payment = paid_payment_for(user)

      StripeStub.expect(:create_refund, 1, fn request ->
        assert request.form["amount"] == "5000"
        StripeStubResponses.refund(request, "re_full")
      end)

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/dashboard/integrations?tab=payments")

      view
      |> element("button[phx-click=open_refund_modal]", "Refund")
      |> render_click()

      view
      |> form("#refund-form", %{"refund_type" => "full"})
      |> render_submit()

      # The Stripe refund runs in start_async; await it before asserting.
      # render_async/2 returns as soon as the task exits, so the budget is
      # sized for a loaded CI box rather than the 100ms ExUnit default.
      render_async(view, 5_000)

      reloaded = BookingPaymentQueries.get(payment.id)
      assert reloaded.status == :refunded
      assert reloaded.refunded_amount_cents == 5000
    end

    test "cancelling the refund modal and opening another payment shows the new one", %{
      conn: conn
    } do
      user = create_onboarded_user()

      insert(:connect_account,
        user: user,
        stripe_account_id: "acct_REFUND",
        charges_enabled: true,
        payouts_enabled: true,
        details_submitted: true
      )

      first = paid_payment_for(user, %{attendee_name: "Ada Lovelace"})
      second = paid_payment_for(user, %{attendee_name: "Grace Hopper"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/dashboard/integrations?tab=payments")

      view
      |> element("button[phx-click=open_refund_modal][phx-value-id='#{first.id}']")
      |> render_click()

      assert view |> element("#refund-modal") |> render() =~ "Ada Lovelace"

      view |> element("#refund-modal button", "Cancel") |> render_click()
      refute has_element?(view, "#refund-modal")

      view
      |> element("button[phx-click=open_refund_modal][phx-value-id='#{second.id}']")
      |> render_click()

      modal = view |> element("#refund-modal") |> render()
      assert modal =~ "Grace Hopper"
      refute modal =~ "Ada Lovelace"
    end

    test "submitting a partial refund updates the row to partially_refunded", %{conn: conn} do
      user = create_onboarded_user()

      insert(:connect_account,
        user: user,
        stripe_account_id: "acct_REFUND",
        charges_enabled: true,
        payouts_enabled: true,
        details_submitted: true
      )

      payment = paid_payment_for(user)

      StripeStub.expect(:create_refund, 1, fn request ->
        assert request.form["amount"] == "1500"
        StripeStubResponses.refund(request, "re_partial")
      end)

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/dashboard/integrations?tab=payments")

      view
      |> element("button[phx-click=open_refund_modal]", "Refund")
      |> render_click()

      view
      |> form("#refund-form", %{"refund_type" => "partial", "amount" => "15.00"})
      |> render_submit()

      # The Stripe refund runs in start_async; await it before asserting.
      render_async(view, 5_000)

      reloaded = BookingPaymentQueries.get(payment.id)
      assert reloaded.status == :partially_refunded
      assert reloaded.refunded_amount_cents == 1500
    end

    # Refusing another host's payment id now lives in
    # `TymeslotWeb.Dashboard.PaymentsSettingsCrossTenantTest`, together with the
    # submit and async-refund halves of the same guarantee, so the whole refund
    # authorization story can be run as one `--only cross_tenant` slice.
  end
end
