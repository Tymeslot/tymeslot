defmodule TymeslotWeb.E2E.PasswordToggleTest do
  @moduledoc """
  The eye button beside a password field (`PasswordToggle`, in
  `assets/js/password_toggle.js`) shows and hides what was typed, and keeps
  it shown when the server redraws the field with an error. On sign-up the
  same hook ticks the password checklist off as the rules are met, against
  the patterns the server enforces.
  """

  use TymeslotWeb.BrowserCase, async: false

  @moduletag :e2e
  @moduletag :auth
  @moduletag sync: :browser

  @password "#password-input"
  @toggle "#password-toggle"

  test "the eye button shows and hides the password on the login page",
       %{conn: conn} do
    conn
    |> visit("/auth/login")
    |> wait_for_live()
    |> fill_field(@password, "Secret123!")
    |> assert_hidden()
    |> click(@toggle)
    |> assert_shown()
    |> click(@toggle)
    |> assert_hidden()
  end

  test "on sign-up the checklist ticks as rules are met, and a shown password stays shown",
       %{conn: conn} do
    conn =
      conn
      |> visit("/auth/signup")
      |> wait_for_live()
      |> fill_field(@password, "abcdefgh")
      |> assert_rules(met: ~w(length lowercase), unmet: ~w(uppercase number special))
      |> click(@toggle)
      |> assert_shown()
      |> fill_field("input[name='user[email]']", "toggle-#{System.unique_integer()}@ex.com")

    # The server refuses the password and redraws the field under its error;
    # the field stays shown.
    conn =
      conn
      |> click("#signup-form button[type='submit']")
      |> assert_has("#signup-password-toggle-container", text: "uppercase letter")
      |> assert_shown()

    conn
    |> fill_field(@password, "Abcdefg1!")
    |> assert_rules(met: ~w(length lowercase uppercase number special), unmet: [])
  end

  # Any redraw of the form (here the email's own check when the field is left)
  # puts back the server's all-unmet checklist; the hook re-ticks it from the
  # field's value after every patch, not only on a keystroke.
  test "on sign-up the checklist still reflects the password after the server redraws the form",
       %{conn: conn} do
    conn
    |> visit("/auth/signup")
    |> wait_for_live()
    |> fill_field(@password, "abcdefgh")
    |> assert_rules(met: ~w(length lowercase), unmet: ~w(uppercase number special))
    |> type("input[name='user[email]']", "not-an-email")
    |> press_key("Tab")
    |> assert_has("#signup-form", text: "Email format is invalid")
    |> assert_rules(met: ~w(length lowercase), unmet: ~w(uppercase number special))
  end

  defp assert_shown(conn) do
    conn
    |> assert_has("#{@password}[type='text']")
    |> assert_has("#{@toggle} [data-eye-closed]")
    |> assert_attached("#{@toggle} [data-eye-open]")
    |> refute_has("#{@toggle} [data-eye-open]")
  end

  defp assert_hidden(conn) do
    conn
    |> assert_has("#{@password}[type='password']")
    |> assert_has("#{@toggle} [data-eye-open]")
    |> assert_attached("#{@toggle} [data-eye-closed]")
    |> refute_has("#{@toggle} [data-eye-closed]")
  end

  # Each rule shows its tick once met and its empty circle until then.
  defp assert_rules(conn, met: met, unmet: unmet) do
    conn =
      Enum.reduce(met, conn, fn rule, conn ->
        conn
        |> assert_has("#req-#{rule} [data-rule-met]")
        |> assert_attached("#req-#{rule} [data-rule-unmet]")
        |> refute_has("#req-#{rule} [data-rule-unmet]")
      end)

    Enum.reduce(unmet, conn, fn rule, conn ->
      conn
      |> assert_has("#req-#{rule} [data-rule-unmet]")
      |> assert_attached("#req-#{rule} [data-rule-met]")
      |> refute_has("#req-#{rule} [data-rule-met]")
    end)
  end
end
