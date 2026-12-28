defmodule TymeslotWeb.Dashboard.PaymentsRefusalTest do
  @moduledoc """
  What a host who may not use meeting payments is told, on the page they end
  up on: only a plan refusal speaks of plans.
  """
  use TymeslotWeb.LiveCase, async: true

  @moduletag :payments
  @moduletag :live

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory
  import Tymeslot.StripeConnectTestHelpers, only: [enable_meeting_payments: 1]

  alias Tymeslot.Features.DefaultAccessChecker
  alias Tymeslot.MeetingTypes

  defmodule LapsedPlanChecker do
    @behaviour Tymeslot.Features.CheckerBehaviour
    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :meeting_payments), do: {:error, :insufficient_plan}
    def check_access(_user_id, _feature), do: :ok
  end

  defmodule FailingChecker do
    @behaviour Tymeslot.Features.CheckerBehaviour
    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :meeting_payments), do: raise("plan lookup failed")
    def check_access(_user_id, _feature), do: :ok
  end

  defmodule UpgradePrompt do
    use Phoenix.LiveComponent

    @impl Phoenix.LiveComponent
    def render(assigns), do: ~H|<div id="upgrade-prompt">Upgrade</div>|
  end

  @switched_off "Meeting payments are not enabled for this account."
  @plan "Meeting payments require an upgraded plan."
  @try_again "Unable to verify subscription status. Please try again."
  @plan_copy "This meeting type uses a feature your current plan does not include"

  setup :setup_dashboard_user

  # The operator has payments off; only the default checker reads that.
  defp use_checker(checker) do
    with_scoped_config(:tymeslot,
      feature_access_checker: checker,
      meeting_payments_enabled: false
    )
  end

  defp open_editor(conn, meeting_type) do
    {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")

    view
    |> element("button[phx-click='edit_type'][phx-value-id='#{meeting_type.id}']")
    |> render_click()

    view
  end

  # The page `conn`'s redirects end on, as the browser follows them.
  defp follow(%{status: 302} = conn), do: conn |> get(redirected_to(conn)) |> follow()
  defp follow(conn), do: html_response(conn, 200)

  for {name, checker, shown} <- [
        {"switched off by the operator", DefaultAccessChecker, @switched_off},
        {"a lapsed plan", LapsedPlanChecker, @plan},
        {"a failed plan lookup", FailingChecker, @try_again}
      ] do
    @tag :capture_log
    test "an old payments link: #{name}", %{conn: conn} do
      use_checker(unquote(checker))
      html = conn |> get(~p"/dashboard/payments") |> follow()

      assert html =~ unquote(shown)

      for other <- [@switched_off, @plan, @try_again] -- [unquote(shown)],
          do: refute(html =~ other)
    end

    @tag :capture_log
    test "connecting Stripe from a stale tab: #{name}", %{conn: conn} do
      enable_meeting_payments(%{})
      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=payments")

      use_checker(unquote(checker))
      view |> element("#stripe-connect-start") |> render_click()
      html = render(view)

      assert html =~ unquote(shown)

      for other <- [@switched_off, @plan, @try_again] -- [unquote(shown)],
          do: refute(html =~ other)
    end
  end

  describe "with an upgrade prompt registered for meeting payments" do
    setup do
      with_scoped_config(:tymeslot, :feature_placeholder_components,
        meeting_payments: UpgradePrompt
      )
    end

    test "a host whose plan refuses payments sees it on the Payments tab", %{conn: conn} do
      use_checker(LapsedPlanChecker)
      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations")

      view
      |> element(~s(a[href="/dashboard/integrations?tab=payments"]))
      |> render_click()

      assert has_element?(view, ~s([data-tab-panel="payments"] #upgrade-prompt))
      refute has_element?(view, "#stripe-connect-start")
    end

    test "an old payments link opens it, with no error beside it", %{conn: conn} do
      use_checker(LapsedPlanChecker)
      html = conn |> get(~p"/dashboard/payments") |> follow()

      assert html =~ ~s(id="upgrade-prompt")
      refute html =~ @plan
    end

    test "the meeting type form shows it in place of the payments section",
         %{conn: conn, user: user} do
      use_checker(LapsedPlanChecker)
      view = open_editor(conn, insert(:meeting_type, user: user))

      assert has_element?(view, "#upgrade-prompt")
      refute has_element?(view, "#payment-required-toggle")
    end

    for {name, checker} <- [
          {"switched off by the operator", DefaultAccessChecker},
          {"a failed plan lookup", FailingChecker}
        ] do
      @tag :capture_log
      test "is not shown where an upgrade would change nothing: #{name}",
           %{conn: conn, user: user} do
        use_checker(unquote(checker))
        {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=payments")

        assert has_element?(view, ~s([data-tab-panel="calendars"]))
        refute has_element?(view, ~s(a[href="/dashboard/integrations?tab=payments"]))

        refute conn
               |> open_editor(insert(:meeting_type, user: user))
               |> has_element?("#upgrade-prompt")
      end
    end

    test "a host with payments to settle keeps the payments screen", %{conn: conn, user: user} do
      use_checker(LapsedPlanChecker)
      insert(:connect_account, user: user, charges_enabled: true)
      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=payments")

      assert has_element?(view, ~s([data-tab-panel="payments"]))
      refute has_element?(view, "#upgrade-prompt")
    end
  end

  test "the payments controller's own error is kept", %{conn: conn} do
    use_checker(DefaultAccessChecker)
    html = conn |> get(~p"/dashboard/payments/connect/callback?error=server_error") |> follow()

    assert html =~ "Stripe could not complete the connection. Please try again."
    refute html =~ @switched_off
  end

  for {name, checker, shown} <- [
        {"switched off by the operator", DefaultAccessChecker, @switched_off},
        {"a lapsed plan", LapsedPlanChecker, @plan_copy},
        {"a failed plan lookup", FailingChecker, @try_again}
      ] do
    @tag :capture_log
    test "duplicating a paid meeting type: #{name}", %{conn: conn, user: user} do
      use_checker(unquote(checker))
      paid = insert(:meeting_type, user: user, payment_required: true, price_cents: 5000)

      {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")
      view |> element("[phx-click='duplicate_type'][phx-value-id='#{paid.id}']") |> render_click()
      html = render(view)

      assert has_element?(view, "#app-flash-group-error", unquote(shown))

      for other <- [@switched_off, @plan_copy, @try_again] -- [unquote(shown)],
          do: refute(html =~ other)

      assert Enum.map(MeetingTypes.get_all_meeting_types(user.id), & &1.id) == [paid.id]
    end
  end
end
