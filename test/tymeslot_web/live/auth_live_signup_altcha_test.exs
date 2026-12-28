defmodule TymeslotWeb.AuthLiveSignupAltchaTest do
  @moduledoc """
  The signup form under the ALTCHA provider: the widget renders under the
  form's `user` params, a solved payload signs up, and a refused submit resets
  the widget, since the payload it spent is accepted only once.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :auth
  @moduletag :security

  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Captcha.Altcha
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Test.AltchaHelpers

  setup do
    with_scoped_config(:tymeslot, :captcha, signup_enabled: true, provider: "altcha")
    :ok
  end

  test "signup renders the widget under user[altcha]", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/auth/signup")

    assert has_element?(
             view,
             "form#signup-form div#signup-altcha[phx-update='ignore'][phx-hook='Altcha'] altcha-widget[name='user[altcha]']"
           )

    refute has_element?(view, "form#signup-form[phx-hook]")
    refute has_element?(view, "[name='user[g-recaptcha-response]']")
    refute render(view) =~ "protected by reCAPTCHA"
  end

  test "the widget does not record the visitor's pointer, scroll or focus activity",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/auth/signup")

    assert [configuration] =
             view
             |> render()
             |> Floki.parse_document!()
             |> Floki.find("#signup-altcha altcha-widget")
             |> Floki.attribute("configuration")

    assert %{"humanInteractionSignature" => false} = Jason.decode!(configuration)
  end

  test "a solved payload signs up", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/auth/signup")

    submit_signup(view, "altcha-signup@example.com", AltchaHelpers.solved_payload())

    assert_patch(view, ~p"/auth/verify-email?signed_up=1")
    assert Repo.aggregate(UserSchema, :count, :id) == 1
  end

  test "a replayed payload is refused and the widget is reset", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/auth/signup")
    payload = AltchaHelpers.solved_payload()
    :ok = Altcha.verify(payload)

    submit_signup(view, "altcha-replay@example.com", payload)

    assert_push_event(view, "captcha:reset", %{})
    assert render(view) =~ "Security verification failed"
    assert Repo.aggregate(UserSchema, :count, :id) == 0
  end

  # Sign-up runs the bot check before it validates the fields, so a field it
  # then rejects has spent the payload.
  test "a field refused after a passed check resets the widget", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/auth/signup")
    payload = AltchaHelpers.solved_payload()

    view
    |> form("#signup-form", %{
      "user" => %{"email" => "altcha-weak@example.com", "password" => "short"}
    })
    |> render_submit(%{"user" => %{"altcha" => payload}})

    assert_push_event(view, "captcha:reset", %{})
    assert {:error, :replayed} = Altcha.verify(payload)
  end

  # A submit without a payload spent nothing; a reset would cut short a solve
  # still running in the visitor's browser.
  test "a submit without a payload leaves the widget as it is", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/auth/signup")

    assert submit_signup(view, "altcha-none@example.com", "") =~
             "Security verification unavailable"

    refute_push_event(view, "captcha:reset", %{})
    assert Repo.aggregate(UserSchema, :count, :id) == 0
  end

  test "a page served over plain HTTP is told the form cannot be verified", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/auth/signup")

    assert submit_signup(view, "altcha-insecure@example.com", "ALTCHA_INSECURE_CONTEXT") =~
             "Security verification needs a secure (HTTPS) connection"

    refute_push_event(view, "captcha:reset", %{})
    assert Repo.aggregate(UserSchema, :count, :id) == 0
  end

  # The source's rate limit comes before the bot check: the payload is
  # unspent, so the widget keeps it.
  test "a rate-limited submit leaves the widget as it is", %{conn: conn} do
    for _i <- 1..5, do: RateLimiter.check(:signup_ip, "127.0.0.1")
    {:ok, view, _html} = live(conn, ~p"/auth/signup")
    payload = AltchaHelpers.solved_payload()

    assert submit_signup(view, "altcha-limited@example.com", payload) =~ "signup attempts"

    refute_push_event(view, "captcha:reset", %{})
    assert :ok = Altcha.verify(payload)
  end

  # The widget writes its hidden input on the client, so the payload is sent
  # beside the fields the form helper can see, as the browser would post it.
  defp submit_signup(view, email, payload) do
    view
    |> form("#signup-form", %{"user" => %{"email" => email, "password" => "ValidPassword123!"}})
    |> render_submit(%{"user" => %{"altcha" => payload}})
  end
end
