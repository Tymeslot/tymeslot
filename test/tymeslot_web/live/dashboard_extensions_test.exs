defmodule TymeslotWeb.DashboardExtensionsTest do
  use TymeslotWeb.LiveCase, async: false
  @moduletag :utils
  @moduletag sync: [:app_env, :global_state]

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Tymeslot.AuthTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Infrastructure.DashboardCache
  alias TymeslotWeb.Components.CoreComponents.Heroicons

  setup_all do
    case Process.whereis(DashboardCache) do
      nil -> start_supervised!(DashboardCache)
      _pid -> :ok
    end

    :ok
  end

  setup %{conn: conn} do
    DashboardCache.clear_all()

    user = insert(:user, onboarding_completed_at: DateTime.utc_now())

    _profile =
      insert(:profile,
        user: user,
        username: "testuser",
        full_name: "Test User",
        booking_theme: "1"
      )

    conn =
      conn
      |> init_test_session(%{})
      |> log_in_user(user)

    # Save original config
    original_sidebar = Application.get_env(:tymeslot, :dashboard_sidebar_extensions)
    original_components = Application.get_env(:tymeslot, :dashboard_action_components)
    original_notices = Application.get_env(:tymeslot, :dashboard_notice_components)
    original_profile_sections = Application.get_env(:tymeslot, :profile_section_components)

    on_exit(fn ->
      # Restore original config
      Application.put_env(:tymeslot, :dashboard_sidebar_extensions, original_sidebar)
      Application.put_env(:tymeslot, :dashboard_action_components, original_components)
      Application.put_env(:tymeslot, :dashboard_notice_components, original_notices)
      Application.put_env(:tymeslot, :profile_section_components, original_profile_sections)
    end)

    %{conn: conn, user: user}
  end

  describe "dashboard without extensions" do
    test "renders standard navigation items only", %{conn: conn} do
      # Clear extensions
      Application.put_env(:tymeslot, :dashboard_sidebar_extensions, [])
      Application.put_env(:tymeslot, :dashboard_action_components, %{})

      {:ok, _view, html} = live(conn, ~p"/dashboard/overview")

      # Standard navigation items should be present
      assert html =~ "Overview"
      assert html =~ "Meetings"
      assert html =~ "Meeting Types"
      assert html =~ "Availability"
      assert html =~ "Booking pages"
      assert html =~ "Profile"
    end

    test "does not show extension navigation items", %{conn: conn} do
      # Clear extensions
      Application.put_env(:tymeslot, :dashboard_sidebar_extensions, [])
      Application.put_env(:tymeslot, :dashboard_action_components, %{})

      {:ok, _view, html} = live(conn, ~p"/dashboard/overview")

      # Extension items should not be present
      refute html =~ "Test Extension"
      refute html =~ "Custom Feature"
    end
  end

  defmodule NoticeComponent do
    use Phoenix.LiveComponent

    @impl Phoenix.LiveComponent
    def render(assigns) do
      ~H"""
      <p id="test-notice">Notice for {@current_user.email}</p>
      """
    end
  end

  describe "dashboard notices" do
    setup do
      Application.put_env(:tymeslot, :dashboard_notice_components, [NoticeComponent])
      :ok
    end

    test "an overlay's notice renders on the overview, for the signed-in user", %{
      conn: conn,
      user: user
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/overview")

      assert has_element?(view, "#test-notice", "Notice for #{user.email}")
    end

    test "notices stay off every other dashboard page", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/settings")

      refute has_element?(view, "#test-notice")
    end
  end

  defmodule ProfileSectionComponent do
    use Phoenix.LiveComponent

    @impl Phoenix.LiveComponent
    def render(assigns) do
      ~H"""
      <p id="test-profile-section">Section for {@current_user.email}</p>
      """
    end
  end

  describe "profile sections" do
    test "an overlay's section renders on the Profile page, for the signed-in user", %{
      conn: conn,
      user: user
    } do
      Application.put_env(:tymeslot, :profile_section_components, [ProfileSectionComponent])

      {:ok, view, _html} = live(conn, ~p"/dashboard/settings")

      assert has_element?(view, "#test-profile-section", "Section for #{user.email}")
    end

    test "the Profile page renders without any overlay section", %{conn: conn} do
      Application.put_env(:tymeslot, :profile_section_components, [])

      {:ok, view, _html} = live(conn, ~p"/dashboard/settings")

      assert has_element?(view, "#time-format-form-container")
      refute has_element?(view, "#test-profile-section")
    end
  end

  describe "dashboard with extensions" do
    setup do
      # Register test extensions
      Application.put_env(:tymeslot, :dashboard_sidebar_extensions, [
        %{
          id: :test_extension,
          label: "Test Extension",
          icon: "hero-puzzle-piece",
          path: "/dashboard/test-extension",
          action: :test_extension
        },
        %{
          id: :another_feature,
          label: "Another Feature",
          icon: "hero-code-bracket",
          path: "/dashboard/another-feature",
          action: :another_feature
        }
      ])

      Application.put_env(:tymeslot, :dashboard_action_components, %{
        test_extension: TymeslotWeb.DashboardExtensionsTest.TestComponent,
        another_feature: TymeslotWeb.DashboardExtensionsTest.AnotherComponent
      })

      :ok
    end

    test "renders extension navigation items in sidebar", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dashboard/overview")

      # Extension items should be present
      assert html =~ "Test Extension"
      assert html =~ "Another Feature"

      # Standard items should still be present
      assert html =~ "Overview"
      assert html =~ "Meetings"
    end

    test "extension navigation items have correct paths", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dashboard/overview")

      # Check that links have correct hrefs (Phoenix renders navigate as data-phx-link="redirect")
      assert html =~ "/dashboard/test-extension"
      assert html =~ "/dashboard/another-feature"
      assert html =~ "data-phx-link=\"redirect\""
    end

    test "clicking extension navigation item updates current action", %{conn: conn} do
      # Mock the test component to avoid errors
      defmodule TymeslotWeb.DashboardExtensionsTest.TestComponent do
        use Phoenix.LiveComponent

        @impl Phoenix.LiveComponent
        def update(assigns, socket) do
          {:ok, assign(socket, assigns)}
        end

        @impl Phoenix.LiveComponent
        def render(assigns) do
          ~H"""
          <div data-test="test-extension">
            <h1>Test Extension Component</h1>
          </div>
          """
        end
      end

      {:ok, view, _html} = live(conn, ~p"/dashboard/overview")

      # Verify sidebar is rendered
      assert has_element?(view, "aside#dashboard-sidebar")

      # Note: Actual navigation would require the route to be registered
      # We can verify the link exists with correct attributes (Phoenix uses href for patch)
      assert has_element?(view, ~s(a[href="/dashboard/test-extension"]))
    end
  end

  describe "page titles with extensions" do
    setup do
      Application.put_env(:tymeslot, :dashboard_sidebar_extensions, [
        %{
          id: :custom_page,
          label: "Custom Page",
          icon: "hero-home",
          path: "/dashboard/custom-page",
          action: :custom_page
        }
      ])

      :ok
    end

    test "generates correct page title from extension label" do
      alias TymeslotWeb.Helpers.PageTitles

      # Extension action should use the label from config
      assert PageTitles.dashboard_title(:custom_page) == "Custom Page - Dashboard"
    end

    test "falls back to generic title for unknown action" do
      alias TymeslotWeb.Helpers.PageTitles

      # Unknown action not in extensions
      assert PageTitles.dashboard_title(:totally_unknown) == "Dashboard"
    end

    test "standard actions still have their original titles" do
      alias TymeslotWeb.Helpers.PageTitles

      # Standard actions should not be affected
      assert PageTitles.dashboard_title(:overview) == "Overview - Dashboard"
      assert PageTitles.dashboard_title(:calendar) == "Dashboard"
      assert PageTitles.dashboard_title(:settings) == "Profile - Dashboard"
      assert PageTitles.dashboard_title(:availability) == "Availability - Dashboard"
    end
  end

  describe "extension icon rendering" do
    setup do
      Application.put_env(:tymeslot, :dashboard_sidebar_extensions, [
        %{
          id: :icon_test,
          label: "Icon Test",
          icon: "hero-puzzle-piece",
          path: "/dashboard/icon-test",
          action: :icon_test
        }
      ])

      :ok
    end

    test "renders icon component for extension", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/overview")

      # An unknown icon name degrades to an empty <span>, so assert the nav item
      # carries the resolved heroicon markup itself.
      icon = view |> element(~s(a[href="/dashboard/icon-test"] svg)) |> render()

      {:ok, heroicon} = Heroicons.fetch("hero-puzzle-piece")
      [_full, path_data] = Regex.run(~r/ d="([^"]+)"/, heroicon.body)

      assert icon =~ path_data
    end
  end

  describe "malformed extension icon" do
    test "drops extension with atom icon and still renders the dashboard", %{conn: conn} do
      Application.put_env(:tymeslot, :dashboard_sidebar_extensions, [
        %{
          id: :bad_atom_icon,
          label: "Bad Atom Icon",
          icon: :home,
          path: "/dashboard/bad-atom-icon",
          action: :bad_atom_icon
        }
      ])

      {:ok, _view, html} = live(conn, ~p"/dashboard/overview")

      # Dashboard must still render — no FunctionClauseError from <.icon>
      assert html =~ "Overview"
      refute html =~ "Bad Atom Icon"
    end

    test "drops extension with nil icon and still renders the dashboard", %{conn: conn} do
      Application.put_env(:tymeslot, :dashboard_sidebar_extensions, [
        %{
          id: :bad_nil_icon,
          label: "Bad Nil Icon",
          icon: nil,
          path: "/dashboard/bad-nil-icon",
          action: :bad_nil_icon
        }
      ])

      {:ok, _view, html} = live(conn, ~p"/dashboard/overview")

      assert html =~ "Overview"
      refute html =~ "Bad Nil Icon"
    end
  end

  describe "multiple extensions ordering" do
    setup do
      Application.put_env(:tymeslot, :dashboard_sidebar_extensions, [
        %{
          id: :first,
          label: "First Extension",
          icon: "hero-home",
          path: "/dashboard/first",
          action: :first
        },
        %{
          id: :second,
          label: "Second Extension",
          icon: "hero-user",
          path: "/dashboard/second",
          action: :second
        },
        %{
          id: :third,
          label: "Third Extension",
          icon: "hero-calendar-days",
          path: "/dashboard/third",
          action: :third
        }
      ])

      :ok
    end

    test "renders extensions in the order they are configured", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dashboard/overview")

      # All extensions should be present
      assert html =~ "First Extension"
      assert html =~ "Second Extension"
      assert html =~ "Third Extension"

      # Check ordering by finding their positions in the HTML
      first_pos = elem(:binary.match(html, "First Extension"), 0)
      second_pos = elem(:binary.match(html, "Second Extension"), 0)
      third_pos = elem(:binary.match(html, "Third Extension"), 0)

      assert first_pos < second_pos
      assert second_pos < third_pos
    end
  end

  describe "extension integration with core features" do
    setup do
      Application.put_env(:tymeslot, :dashboard_sidebar_extensions, [
        %{
          id: :integrated,
          label: "Integrated Feature",
          icon: "hero-squares-2x2",
          path: "/dashboard/integrated",
          action: :integrated
        }
      ])

      :ok
    end

    test "sidebar mobile menu includes extensions", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/overview")

      # One sidebar serves both mobile and desktop, so the extension must be a
      # nav link inside the drawer — the label appearing anywhere is not enough.
      assert has_element?(
               view,
               ~s(aside#dashboard-sidebar a[href="/dashboard/integrated"]),
               "Integrated Feature"
             )
    end

    test "extensions appear in Account section of sidebar", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dashboard/overview")

      # Check that extension appears after the Account section marker
      # The sidebar code places extensions in the Account section
      assert html =~ "Account"
      assert html =~ "Integrated Feature"

      # Verify it's in the right section by checking HTML structure
      # Extensions are rendered via the for loop in the Account section
      account_section_start = elem(:binary.match(html, "Account"), 0)
      extension_pos = elem(:binary.match(html, "Integrated Feature"), 0)

      assert extension_pos > account_section_start
    end
  end
end
