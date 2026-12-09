defmodule TymeslotWeb.E2E.BotProtectionSignupTest do
  @moduledoc """
  Signup in a real browser with ALTCHA on: the widget loads when the visitor
  starts on the form, its worker solves the challenge under the real CSP,
  and the server accepts the solution the browser made.
  """
  use TymeslotWeb.BrowserCase, async: false

  import Tymeslot.Test.CaptchaTestHelpers, only: [use_provider_node_wide: 2]
  import TymeslotWeb.E2E.BookerSteps, only: [wait_for_captcha: 1]

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.Captcha.SpentChallengeSchema

  @moduletag :e2e
  @moduletag :auth
  @moduletag :security
  @moduletag sync: :browser

  test "a visitor signs up with ALTCHA", %{conn: conn} do
    use_provider_node_wide(:altcha, booking_enabled: false, signup_enabled: true)
    email = "altcha-signup-#{System.unique_integer([:positive])}@example.com"

    conn
    |> visit("/auth/signup")
    |> wait_for_live()
    |> assert_attached("form#signup-form altcha-widget[name='user[altcha]']")
    |> fill_field("input[name='user[email]']", email)
    |> fill_field("#password-input", default_password())
    |> wait_for_captcha()
    |> click("button[type='submit']")
    # Unique to the verify-email screen: the signup page's own login button
    # reads "Log in".
    |> assert_has("button", text: "Back to Login")

    assert [%UserSchema{email: ^email}] = Repo.all(UserSchema)
    assert Repo.aggregate(SpentChallengeSchema, :count) == 1
  end
end
