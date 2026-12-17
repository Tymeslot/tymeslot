defmodule TymeslotWeb.AccountLiveTest do
  use TymeslotWeb.ConnCase, async: false

  @moduletag :auth
  @moduletag sync: [:logger, :app_env]

  import Phoenix.LiveViewTest
  import Tymeslot.TestFixtures
  import Tymeslot.AuthTestHelpers
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.Auth
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Onboarding
  alias Tymeslot.Profiles.ProfileQueries
  alias Tymeslot.Repo
  alias Tymeslot.Security.{Password, RateLimiter}
  alias Tymeslot.Test.LogCapture
  alias TymeslotWeb.Helpers.ClientIP

  setup %{conn: conn} do
    user = create_user_fixture()
    # Ensure user is fully verified and onboarded
    {:ok, user} =
      user
      |> Changeset.change(%{
        verified_at: DateTime.utc_now(:second),
        onboarding_completed_at: DateTime.utc_now(:second)
      })
      |> Repo.update()

    # Get profile created by fixture
    profile = ProfileQueries.get_by_user_id(user.id)
    %{conn: log_in_user(conn, user), user: user, profile: profile}
  end

  describe "disconnected mount" do
    test "account page returns HTML before WebSocket upgrade", %{conn: conn} do
      conn = get(conn, ~p"/dashboard/account")
      assert html_response(conn, 200)

      {:ok, _view, _html} = live(conn)
    end
  end

  describe "Account Security Page" do
    test "renders account security page", %{conn: conn, user: user} do
      {:ok, _view, html} = live(conn, ~p"/dashboard/account")

      assert html =~ "Account Security"
      assert html =~ "Email Address"
      assert html =~ "Password"
      assert html =~ user.email
    end

    test "says how long ago a pending email change was sent, as one sentence", %{
      conn: conn,
      user: user
    } do
      user
      |> Changeset.change(
        pending_email: "new@example.com",
        email_change_sent_at: DateTime.add(DateTime.utc_now(:second), -300, :second)
      )
      |> Repo.update!()

      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      assert render(view) =~ "Sent 5 minutes ago"
    end

    test "Back to Dashboard navigates rather than patches, as it leaves this LiveView", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      assert has_element?(
               view,
               ~s(a[href="/dashboard"][data-phx-link="redirect"]),
               "Back to Dashboard"
             )
    end

    test "toggles email form", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      assert view |> element("button", "Change Email") |> render_click() =~ "New Email Address"
      # Empty required fields reach the server, which answers in the form.
      assert has_element?(view, "#account-email-form[novalidate]")
      assert view |> element("button", "Cancel") |> render_click() =~ "Change Email"
    end

    test "toggles password form", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      assert view |> element("button", "Change Password") |> render_click() =~ "Current Password"
      # Empty required fields reach the server, which answers in the form.
      assert has_element?(view, "#account-password-form[novalidate]")
      assert view |> element("button", "Cancel") |> render_click() =~ "Change Password"
    end
  end

  describe "Email Changes" do
    test "updates email with valid data", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      view |> element("button", "Change Email") |> render_click()

      new_email = "new-email@example.com"

      view
      |> form("form[phx-submit='update_email']", %{
        "email_form" => %{
          "new_email" => new_email,
          "current_password" => "Password123!"
        }
      })
      |> render_submit()

      assert render(view) =~ "Email Change Pending"
      assert render(view) =~ new_email

      # Verify user in DB
      updated_user = Repo.get(UserSchema, user.id)
      assert updated_user.pending_email == new_email
    end

    test "shows error for incorrect password on email change", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      view |> element("button", "Change Email") |> render_click()

      html =
        view
        |> form("form[phx-submit='update_email']", %{
          "email_form" => %{
            "new_email" => "valid@example.com",
            "current_password" => "WrongPassword123!"
          }
        })
        |> render_submit()

      assert html =~ "Current password is incorrect"
      assert has_element?(view, ~s(input[name="email_form[current_password]"][aria-invalid]))
    end

    test "accepts a current password set under an older, weaker policy", %{
      conn: conn,
      user: user
    } do
      set_legacy_password(user)
      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      view |> element("button", "Change Email") |> render_click()

      view
      |> form("form[phx-submit='update_email']", %{
        "email_form" => %{
          "new_email" => "legacy-user@example.com",
          "current_password" => "legacypassword1"
        }
      })
      |> render_submit()

      assert Repo.get(UserSchema, user.id).pending_email == "legacy-user@example.com"
    end

    test "can cancel a pending email change", %{conn: conn, user: user} do
      # Setup pending email change
      {:ok, user, _email_change_token} =
        Auth.request_email_change(
          user,
          "pending@example.com",
          "Password123!",
          ClientIP.request_opts(%Plug.Conn{})
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      assert render(view) =~ "Email Change Pending"

      view |> element("button", "Cancel email change") |> render_click()

      refute render(view) =~ "Email Change Pending"

      updated_user = Repo.get(UserSchema, user.id)
      assert is_nil(updated_user.pending_email)
    end
  end

  describe "Password Changes" do
    test "redirects to login with explanatory flash on successful password change", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      view |> element("button", "Change Password") |> render_click()

      view
      |> form("form[phx-submit='update_password']", %{
        "password_form" => %{
          "current_password" => "Password123!",
          "new_password" => "NewPassword123!",
          "new_password_confirmation" => "NewPassword123!"
        }
      })
      |> render_submit()

      flash = assert_redirect(view, ~p"/auth/login")

      assert flash["info"] =~
               "Your password has been changed. Please sign in again with your new password."
    end

    test "audits the change with the request context the LiveView already builds",
         %{conn: conn, user: user} do
      # SecurityLogger emits at :info; config/test.exs pins the primary level to
      # :warning, so it has to come down for the duration. Safe: async: false.
      conn = put_req_header(conn, "user-agent", "TymeslotTestAgent/1.0")

      LogCapture.with_capture([logger_level: :info], fn ->
        {:ok, view, _html} = live(conn, ~p"/dashboard/account")

        view |> element("button", "Change Password") |> render_click()

        view
        |> form("form[phx-submit='update_password']", %{
          "password_form" => %{
            "current_password" => "Password123!",
            "new_password" => "NewPassword123!",
            "new_password_confirmation" => "NewPassword123!"
          }
        })
        |> render_submit()

        assert_redirect(view, ~p"/auth/login")
      end)

      assert_receive {:captured_log, %{meta: %{event_type: "password_change"} = meta}}
      assert meta.user_id == user.id
      # Logged as its network: the redactor truncates every client IP.
      assert meta.ip_address == "127.0.0.0/24"
      assert meta.user_agent == "TymeslotTestAgent/1.0"
    end

    test "accepts a current password set under an older, weaker policy", %{
      conn: conn,
      user: user
    } do
      set_legacy_password(user)
      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      view |> element("button", "Change Password") |> render_click()

      view
      |> form("form[phx-submit='update_password']", %{
        "password_form" => %{
          "current_password" => "legacypassword1",
          "new_password" => "NewPassword123!",
          "new_password_confirmation" => "NewPassword123!"
        }
      })
      |> render_submit()

      assert_redirect(view, ~p"/auth/login")
    end

    test "shows error for password mismatch", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      view |> element("button", "Change Password") |> render_click()

      html =
        view
        |> form("form[phx-submit='update_password']", %{
          "password_form" => %{
            "current_password" => "Password123!",
            "new_password" => "NewPassword123!",
            "new_password_confirmation" => "Mismatch123!"
          }
        })
        |> render_submit()

      assert html =~ "does not match"
    end

    test "shows error for short password", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      view |> element("button", "Change Password") |> render_click()

      html =
        view
        |> form("form[phx-submit='update_password']", %{
          "password_form" => %{
            "current_password" => "Password123!",
            "new_password" => "short",
            "new_password_confirmation" => "short"
          }
        })
        |> render_submit()

      assert html =~ "at least 8 characters"
    end

    test "shows error when new password is the same as current", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      view |> element("button", "Change Password") |> render_click()

      html =
        view
        |> form("form[phx-submit='update_password']", %{
          "password_form" => %{
            "current_password" => "Password123!",
            "new_password" => "Password123!",
            "new_password_confirmation" => "Password123!"
          }
        })
        |> render_submit()

      assert html =~ "different from current"
      assert has_element?(view, ~s(input[name="password_form[new_password]"][aria-invalid]))
    end

    test "a wrong current password equal to the new one is reported as incorrect",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      view |> element("button", "Change Password") |> render_click()

      html =
        view
        |> form("form[phx-submit='update_password']", %{
          "password_form" => %{
            "current_password" => "WrongPassword123!",
            "new_password" => "WrongPassword123!",
            "new_password_confirmation" => "WrongPassword123!"
          }
        })
        |> render_submit()

      assert html =~ "Current password is incorrect"
      refute html =~ "different from current"

      assert has_element?(
               view,
               ~s(input[name="password_form[current_password]"][aria-invalid])
             )
    end

    test "shows a translated domain error next to its field", %{conn: conn, user: user} do
      {:ok, _user} = user |> Changeset.change(locale: "de") |> Repo.update()

      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      render_click(view, "toggle_password_form")

      html =
        view
        |> form("form[phx-submit='update_password']", %{
          "password_form" => %{
            "current_password" => "WrongPassword123!",
            "new_password" => "NewPassword123!",
            "new_password_confirmation" => "NewPassword123!"
          }
        })
        |> render_submit()

      assert html =~ "Das aktuelle Passwort ist falsch"

      assert has_element?(
               view,
               ~s(input[name="password_form[current_password]"][aria-invalid])
             )
    end
  end

  describe "Rate Limiting" do
    setup %{user: user} do
      # Exhaust the account-wide auth ceiling (50 per 30 minutes) before each
      # test; it applies whatever address the request comes from.
      Enum.each(1..50, fn _i ->
        RateLimiter.check_bucket("login:#{user.email}",
          limit: 50,
          window_ms: 1_800_000,
          label: :test,
          operation: "test"
        )
      end)

      :ok
    end

    test "shows rate limit error when email change limit is exceeded", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      view |> element("button", "Change Email") |> render_click()

      view
      |> form("form[phx-submit='update_email']", %{
        "email_form" => %{
          "new_email" => "new@example.com",
          "current_password" => "Password123!"
        }
      })
      |> render_submit()

      # Flash is delivered via handle_info after the submit handler returns
      assert render(view) =~ "reached the limit"
    end

    test "shows rate limit error when password change limit is exceeded", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      view |> element("button", "Change Password") |> render_click()

      view
      |> form("form[phx-submit='update_password']", %{
        "password_form" => %{
          "current_password" => "Password123!",
          "new_password" => "NewPassword123!",
          "new_password_confirmation" => "NewPassword123!"
        }
      })
      |> render_submit()

      # Flash is delivered via handle_info after the submit handler returns
      assert render(view) =~ "reached the limit"
    end
  end

  describe "Social Login Users" do
    setup %{conn: conn} do
      user = insert(:user, provider: "google")
      {:ok, user} = Onboarding.mark_onboarding_complete(user)
      profile = insert(:profile, user: user)
      %{conn: log_in_user(conn, user), user: user, profile: profile}
    end

    test "cannot see change buttons for social accounts", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      # Inert but focusable, with the reason linked and no click to fire.
      button =
        "#toggle_email_form-button[aria-disabled='true'][aria-describedby='toggle_email_form-button-tip']"

      assert has_element?(view, button)
      refute has_element?(view, "#{button}[phx-click]")

      assert has_element?(
               view,
               "#toggle_email_form-button-tip[role='tooltip']",
               "Managed by Google"
             )
    end

    test "cannot toggle forms or update for social users", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      assert render_click(view, "toggle_email_form") =~ "Account Security"
      refute render(view) =~ "New Email Address"

      assert render_click(view, "toggle_password_form") =~ "Account Security"
      refute render(view) =~ "Current Password"

      assert render_submit(view, "update_email", %{"email_form" => %{}}) =~ "Google"
      assert render_submit(view, "update_password", %{"password_form" => %{}}) =~ "Google"
    end
  end

  describe "Language Preference" do
    test "renders a language button per locale with Automatic active by default",
         %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dashboard/account")

      assert html =~ ~s(phx-value-locale="de")
      assert html =~ "Automatic"
      assert html =~ "Deutsch"
      # The Automatic button carries a tooltip explaining what it does.
      assert html =~ "Follow your browser"
      # No saved locale → the Automatic button is the active selection.
      assert html =~ ~r/phx-value-locale=""[^>]*btn-tag-selector-primary--active/s
    end

    test "switching language persists it and re-renders the whole page in the new locale",
         %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      {:ok, _view, html} =
        view
        |> element(~s(button[phx-value-locale="de"]))
        |> render_click()
        |> follow_redirect(conn)

      # Persisted immediately, no separate save step.
      assert Repo.get(UserSchema, user.id).locale == "de"

      # Confirmation flash renders in the newly selected language.
      assert html =~ "Spracheinstellung gespeichert"

      # The remount re-renders every string in German — including ones that
      # depend on no assign and would otherwise stay frozen by LiveView change
      # tracking: the card heading and the "Back to Dashboard" link.
      assert html =~ ~r/>Sprache</
      assert html =~ "Zurück zum Dashboard"

      # The German button is now the active selection.
      assert html =~ ~r/phx-value-locale="de"[^>]*btn-tag-selector-primary--active/s
    end

    test "switching to Automatic clears the persisted locale", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      {:ok, view, _html} =
        view
        |> element(~s(button[phx-value-locale="de"]))
        |> render_click()
        |> follow_redirect(conn)

      assert Repo.get(UserSchema, user.id).locale == "de"

      {:ok, _view, _html} =
        view
        |> element(~s(button[phx-value-locale=""]))
        |> render_click()
        |> follow_redirect(conn)

      assert Repo.get(UserSchema, user.id).locale == nil
    end
  end

  describe "Admin menu visibility" do
    setup do
      original = Application.get_env(:tymeslot, :enable_admin_ui)
      on_exit(fn -> Application.put_env(:tymeslot, :enable_admin_ui, original) end)
      :ok
    end

    test "shows Admin Settings to an admin when the admin UI is enabled",
         %{conn: conn, user: user} do
      Application.put_env(:tymeslot, :enable_admin_ui, true)
      {:ok, _admin} = user |> Changeset.change(%{is_admin: true}) |> Repo.update()

      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      assert open_user_menu(view) =~ "Admin Settings"
    end

    test "hides Admin Settings from an admin when the admin UI is disabled",
         %{conn: conn, user: user} do
      Application.put_env(:tymeslot, :enable_admin_ui, false)
      {:ok, _admin} = user |> Changeset.change(%{is_admin: true}) |> Repo.update()

      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      # The route 404s when the admin UI is off, so the menu entry must not
      # dangle as a dead end.
      refute open_user_menu(view) =~ "Admin Settings"
    end

    test "hides Admin Settings from a non-admin user", %{conn: conn} do
      Application.put_env(:tymeslot, :enable_admin_ui, true)

      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      # Sanity check the menu is actually open, so the refute is meaningful.
      opened = open_user_menu(view)
      assert opened =~ "Sign Out"
      refute opened =~ "Admin Settings"
    end
  end

  describe "Miscellaneous Events" do
    test "validation events are no-ops that leave an open form open", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      # The validate hooks exist so early keystrokes do not trigger validation.
      # Opening a form and typing into it must therefore change nothing at all:
      # the form stays open and no error appears.
      assert render_click(view, "toggle_email_form") =~ "Cancel"
      assert render_click(view, "toggle_password_form") =~ "Cancel"
      opened = render(view)

      render_click(view, "validate_email_field", %{
        "email_form" => %{"email" => "not-an-email"}
      })

      render_click(view, "validate_password_field", %{
        "password_form" => %{"password" => "x"}
      })

      assert render(view) == opened
    end

    test "unknown events and messages change nothing and keep the view alive", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/account")
      baseline = render(view)

      render_click(view, "unknown_event", %{})
      send(view.pid, :unknown_message)

      assert render(view) == baseline
      assert Process.alive?(view.pid)
    end
  end

  # The user dropdown renders its panel (Sign Out, Admin Settings, …) only while
  # open, so tests that assert on menu items must open it first.
  defp open_user_menu(view) do
    view
    |> element("#user-menu button[aria-haspopup='menu']")
    |> render_click()
  end

  # A password that met the policy of its day but lacks the uppercase letter
  # and symbol today's policy requires of a new one.
  defp set_legacy_password(user) do
    user
    |> Changeset.change(%{password_hash: Password.hash_password("legacypassword1")})
    |> Repo.update!()
  end
end
