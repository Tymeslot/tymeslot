defmodule TymeslotWeb.Dashboard.RefusedBookingsNoticeTest do
  @moduledoc """
  The overview tells the host about bookings their sending limit refused,
  and lets them dismiss the notice.
  """
  use TymeslotWeb.ConnCase, async: true

  @moduletag :live
  @moduletag :security

  import Phoenix.LiveViewTest
  import Tymeslot.AuthTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.AccountLimits.SendingBudget.RefusedBookings
  alias Tymeslot.Security.RateLimiter

  setup %{conn: conn} do
    user = insert(:user, onboarding_completed_at: DateTime.utc_now(:second))
    _profile = insert(:profile, user: user, timezone: "Etc/UTC")
    {:ok, conn: log_in_user(conn, user), user: user}
  end

  test "shows nothing when no booking was refused", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/dashboard/overview")

    refute has_element?(view, "#refused-bookings-notice")
  end

  test "says how many bookings were refused and when the limit has room", %{
    conn: conn,
    user: user
  } do
    RefusedBookings.record(user.id)
    RefusedBookings.record(user.id)
    assert :ok = RateLimiter.consume(:sending_budget_new, user.id, 30)

    {:ok, view, _html} = live(conn, ~p"/dashboard/overview")

    assert has_element?(view, "#refused-bookings-notice", "2 bookings on your pages were refused")
    # The window can end after midnight UTC, so late in the day it reads "Tomorrow".
    notice = view |> element("#refused-bookings-notice") |> render()
    assert notice =~ ~r/Room comes back: (Today|Tomorrow) at \d/
  end

  test "says when the limit has room again", %{conn: conn, user: user} do
    RefusedBookings.record(user.id)

    {:ok, view, _html} = live(conn, ~p"/dashboard/overview")

    assert has_element?(view, "#refused-bookings-notice", "A booking on your page was refused")
    assert has_element?(view, "#refused-bookings-notice", "Your limit has room again")
  end

  test "dismissing it hides it, also on the next visit", %{conn: conn, user: user} do
    RefusedBookings.record(user.id)
    {:ok, view, _html} = live(conn, ~p"/dashboard/overview")

    view |> element("#refused-bookings-notice button", "Dismiss") |> render_click()

    refute has_element?(view, "#refused-bookings-notice")

    {:ok, again, _html} = live(conn, ~p"/dashboard/overview")
    refute has_element?(again, "#refused-bookings-notice")
  end
end
