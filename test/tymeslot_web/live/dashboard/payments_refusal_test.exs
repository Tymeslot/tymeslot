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

      assert html =~ unquote(shown)

      for other <- [@switched_off, @plan_copy, @try_again] -- [unquote(shown)],
          do: refute(html =~ other)

      assert Enum.map(MeetingTypes.get_all_meeting_types(user.id), & &1.id) == [paid.id]
    end
  end
end
