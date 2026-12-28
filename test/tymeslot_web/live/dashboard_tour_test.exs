defmodule TymeslotWeb.DashboardTourTest do
  @moduledoc false
  use TymeslotWeb.ConnCase, async: true

  @moduletag :live
  @moduletag :onboarding

  import Phoenix.LiveViewTest
  import Tymeslot.AuthTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Onboarding.DashboardTour
  alias Tymeslot.Repo

  # The fixture host has setup outstanding, so the checklist step is present.
  defp step_count, do: length(DashboardTour.steps(%{checklist_visible?: true}))

  # The step on the card, as {id, its number from 1, how many there are}.
  defp shown_step(view) do
    tour = view |> element("#dashboard-tour") |> render() |> LazyHTML.from_fragment()
    attribute = fn name -> tour |> LazyHTML.attribute(name) |> List.first() end

    {attribute.("data-step"), String.to_integer(attribute.("data-step-index")) + 1,
     String.to_integer(attribute.("data-total-steps"))}
  end

  defp insert_fresh_dashboard_user(opts) do
    seen_at = Keyword.get(opts, :dashboard_tour_seen_at, nil)

    user =
      insert(:user,
        onboarding_completed_at: DateTime.utc_now(:second),
        dashboard_tour_seen_at: seen_at
      )

    _profile = insert(:profile, user: user)
    user
  end

  describe "tour eligibility" do
    test "renders the tour for a user who has not seen it", %{conn: conn} do
      user = insert_fresh_dashboard_user(dashboard_tour_seen_at: nil)

      conn = log_in_user(conn, user)
      {:ok, view, html} = live(conn, ~p"/dashboard")

      assert html =~ "dashboard-tour"
      assert has_element?(view, "#dashboard-tour")
    end

    test "does not render the tour for a user who has already seen it", %{conn: conn} do
      user = insert_fresh_dashboard_user(dashboard_tour_seen_at: DateTime.utc_now(:second))

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, ~p"/dashboard")

      refute has_element?(view, "#dashboard-tour")
    end

    test "does not render the tour on /dashboard/overview even for fresh users", %{conn: conn} do
      user = insert_fresh_dashboard_user(dashboard_tour_seen_at: nil)

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, ~p"/dashboard/overview")

      refute has_element?(view, "#dashboard-tour")
    end
  end

  describe "step navigation" do
    setup %{conn: conn} do
      user = insert_fresh_dashboard_user(dashboard_tour_seen_at: nil)

      {:ok, view, _html} = live(log_in_user(conn, user), ~p"/dashboard")
      %{view: view, user: user}
    end

    test "tour:next advances the step index", %{view: view} do
      assert view |> element("#dashboard-tour") |> render() =~ "data-step-index=\"0\""

      render_click(view, "tour:next")

      assert view |> element("#dashboard-tour") |> render() =~ "data-step-index=\"1\""
    end

    test "tour:back at step 0 stays at 0", %{view: view} do
      render_click(view, "tour:back")
      assert view |> element("#dashboard-tour") |> render() =~ "data-step-index=\"0\""
    end

    test "tour:back after tour:next returns to step 0", %{view: view} do
      render_click(view, "tour:next")
      assert view |> element("#dashboard-tour") |> render() =~ "data-step-index=\"1\""

      render_click(view, "tour:back")
      assert view |> element("#dashboard-tour") |> render() =~ "data-step-index=\"0\""
    end

    test "tour:next past the last step dismisses the overlay", %{view: view} do
      for _step <- 1..(step_count() - 1), do: render_click(view, "tour:next")

      assert has_element?(view, "#dashboard-tour")

      render_click(view, "tour:next")

      refute has_element?(view, "#dashboard-tour")
    end

    test "tour:skip dismisses the overlay", %{view: view, user: user} do
      render_click(view, "tour:skip")
      refute has_element?(view, "#dashboard-tour")
      assert %DateTime{} = Repo.reload!(user).dashboard_tour_seen_at
    end

    test "tour:finish dismisses the overlay", %{view: view, user: user} do
      for _step <- 1..(step_count() - 1), do: render_click(view, "tour:next")

      render_click(view, "tour:finish")
      refute has_element?(view, "#dashboard-tour")
      assert %DateTime{} = Repo.reload!(user).dashboard_tour_seen_at
    end

    test "a step whose anchor the browser can't find is dropped from the tour", %{view: view} do
      render_click(view, "tour:next")
      assert shown_step(view) == {"sidebar_nav", 2, step_count()}

      render_hook(view, "tour:skip-step", %{"anchor" => "sidebar-nav"})
      assert shown_step(view) == {"quick_actions", 2, step_count() - 1}

      # Back passes over it rather than returning to it.
      render_click(view, "tour:back")
      assert shown_step(view) == {"welcome", 1, step_count() - 1}
      render_click(view, "tour:next")
      assert shown_step(view) == {"quick_actions", 2, step_count() - 1}
    end

    test "a late report of an anchor the tour has moved on from drops nothing", %{view: view} do
      for _step <- 1..2, do: render_click(view, "tour:next")

      render_hook(view, "tour:skip-step", %{"anchor" => "sidebar-nav"})

      assert shown_step(view) == {"quick_actions", 3, step_count()}
    end
  end

  describe "the setup checklist going while the tour points at it" do
    setup %{conn: conn} do
      user = insert_fresh_dashboard_user(dashboard_tour_seen_at: nil)
      %{conn: log_in_user(conn, user), user: user}
    end

    test "closing it moves the tour on to the next step, and Back passes over it",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard")
      for _step <- 1..2, do: render_click(view, "tour:next")
      assert shown_step(view) == {"quick_actions", 3, step_count()}

      view |> element("button[phx-click='onboarding:dismiss']") |> render_click()

      assert shown_step(view) == {"user_menu", 3, step_count() - 1}
      assert has_element?(view, "#dashboard-tour", "Step 3 of #{step_count() - 1}")

      render_click(view, "tour:back")
      assert shown_step(view) == {"sidebar_nav", 2, step_count() - 1}
    end

    test "so does doing its last item", %{conn: conn, user: user} do
      insert(:calendar_integration, user: user)
      insert(:video_integration, user: user)
      {:ok, view, _html} = live(conn, ~p"/dashboard")
      for _step <- 1..2, do: render_click(view, "tour:next")

      view |> element("button[phx-value-id='avatar']") |> render_click()
      assert shown_step(view) == {"quick_actions", 3, step_count()}

      view |> element("button[phx-value-id='embed']") |> render_click()
      assert shown_step(view) == {"user_menu", 3, step_count() - 1}
    end

    test "closing it during another step only corrects the count", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard")
      render_click(view, "tour:next")

      view |> element("button[phx-click='onboarding:dismiss']") |> render_click()
      assert shown_step(view) == {"sidebar_nav", 2, step_count() - 1}

      render_click(view, "tour:next")
      assert shown_step(view) == {"user_menu", 3, step_count() - 1}
    end
  end

  describe "marking seen" do
    test "tour:shown marks the user seen", %{conn: conn} do
      user = insert_fresh_dashboard_user(dashboard_tour_seen_at: nil)

      {:ok, view, _html} = live(log_in_user(conn, user), ~p"/dashboard")
      render_hook(view, "tour:shown", %{})

      assert %DateTime{} = Repo.reload!(user).dashboard_tour_seen_at
    end

    test "tour:viewport-too-small dismisses the overlay without marking seen", %{conn: conn} do
      user = insert_fresh_dashboard_user(dashboard_tour_seen_at: nil)

      {:ok, view, _html} = live(log_in_user(conn, user), ~p"/dashboard")
      render_hook(view, "tour:viewport-too-small", %{})

      refute has_element?(view, "#dashboard-tour")
      assert is_nil(Repo.reload!(user).dashboard_tour_seen_at)
    end
  end

  describe "unknown tour events" do
    test "an unrecognised tour:* event is a no-op and does not crash the LiveView",
         %{conn: conn} do
      user = insert_fresh_dashboard_user(dashboard_tour_seen_at: nil)

      {:ok, view, _html} = live(log_in_user(conn, user), ~p"/dashboard")

      # A client pushing an unknown action must not raise FunctionClauseError.
      render_hook(view, "tour:bogus-action", %{})

      # The view is still alive and the tour is untouched.
      assert has_element?(view, "#dashboard-tour")
      assert view |> element("#dashboard-tour") |> render() =~ "data-step-index=\"0\""
      assert is_nil(Repo.reload!(user).dashboard_tour_seen_at)
    end
  end
end
