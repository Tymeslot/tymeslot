defmodule TymeslotWeb.Dashboard.PaymentsConnectTest do
  @moduledoc """
  Starting to connect a Stripe account from the payments settings. The account
  connected receives the money of every paid booking, so a host whose sign-in
  is no longer recent confirms who they are first, and is then sent on to
  Stripe without choosing Connect again.
  """
  use TymeslotWeb.LiveCase, async: true

  @moduletag :payments
  @moduletag :security
  @moduletag :live

  import Tymeslot.AuthTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.StripeConnectTestHelpers, only: [enable_meeting_payments: 1]
  import Tymeslot.TestFixtures

  alias Tymeslot.MeetingPayments.ConnectAccountQueries
  alias Tymeslot.Onboarding.OnboardingQueries

  @page "/dashboard/integrations?tab=payments"
  @password "Password123!"
  @dialog "#confirm-identity-modal"

  setup :enable_meeting_payments

  setup %{conn: conn} do
    {:ok, user} = OnboardingQueries.mark_onboarding_complete(create_user_fixture())
    conn = conn |> init_test_session(%{}) |> fetch_session() |> log_in_user(user)
    {:ok, conn: conn, user: user}
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, @page)
    view
  end

  defp connect(view), do: view |> element("#stripe-connect-start") |> render_click()

  defp confirm(view, password) do
    view
    |> form("#confirm-identity-form", confirm_identity: %{password: password})
    |> render_submit()
  end

  defp assert_sent_to_stripe(view) do
    {url, _flash} = assert_redirect(view)
    assert %URI{host: "connect.stripe.com", path: "/oauth/authorize"} = URI.parse(url)
  end

  test "a host who signed in recently goes straight to Stripe", %{conn: conn, user: user} do
    view = open(conn)
    connect(view)

    assert_sent_to_stripe(view)
    assert ConnectAccountQueries.live_for_user(user.id).oauth_nonce
  end

  test "a lapsed sign-in is confirmed first, then goes on to Stripe", %{conn: conn, user: user} do
    age_sessions(user)
    view = open(conn)
    connect(view)

    assert has_element?(view, @dialog, "Confirm it's you")
    assert has_element?(view, @dialog, "payments")
    assert ConnectAccountQueries.live_for_user(user.id) == nil

    confirm(view, @password)

    assert_sent_to_stripe(view)
    assert ConnectAccountQueries.live_for_user(user.id).oauth_nonce
  end

  test "a wrong password or a cancelled dialog connects nothing", %{conn: conn, user: user} do
    age_sessions(user)
    view = open(conn)
    connect(view)

    confirm(view, "NotMyPassword1!")
    assert has_element?(view, @dialog)

    view |> element("#{@dialog} button", "Cancel") |> render_click()

    refute has_element?(view, @dialog)
    assert has_element?(view, "#stripe-connect-start:not([disabled])")
    assert ConnectAccountQueries.live_for_user(user.id) == nil
  end

  test "an unfinished legacy account is replaced only after confirming too",
       %{conn: conn, user: user} do
    insert(:connect_account, user: user, details_submitted: false)
    age_sessions(user)
    view = open(conn)

    view |> element("#stripe-connect-continue") |> render_click()
    assert has_element?(view, @dialog)
    refute ConnectAccountQueries.live_for_user(user.id).oauth_nonce

    confirm(view, @password)
    assert_sent_to_stripe(view)
  end

  test "a missing client ID is explained", %{conn: conn} do
    with_scoped_config(:tymeslot, stripe_connect_client_id: nil)
    view = open(conn)
    connect(view)

    assert render(view) =~ "not fully set up on this server"
  end

  test "an account connected in another tab meanwhile is not replaced",
       %{conn: conn, user: user} do
    view = open(conn)
    insert(:connect_account, user: user, oauth_connected_at: DateTime.utc_now(:second))
    connect(view)

    assert render(view) =~ "A Stripe account is already connected."
    refute ConnectAccountQueries.live_for_user(user.id).oauth_nonce
  end

  test "the address the connection used to be posted to is gone", %{conn: conn} do
    assert conn |> post("/dashboard/payments/connect") |> response(404)
  end
end
