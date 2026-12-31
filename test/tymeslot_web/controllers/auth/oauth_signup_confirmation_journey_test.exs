defmodule TymeslotWeb.OAuthSignupConfirmationJourneyTest do
  @moduledoc """
  A social sign-up whose email address the visitor typed, driven end to end
  through the router: the verify screen, and the emailed link that creates the
  account, opened in the same browser or in another one. Only the provider's
  HTTP endpoints are stubbed (`Tymeslot.Test.OAuthProviderStub`).
  """

  use TymeslotWeb.ConnCase, async: true

  @moduletag :auth
  @moduletag :controllers
  @moduletag :integration

  use Oban.Testing, repo: Tymeslot.Repo

  import Phoenix.LiveViewTest
  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]
  import Tymeslot.Factory, only: [insert: 2]
  import Tymeslot.Test.OAuthProviderStub
  import Tymeslot.Test.SocialSignupHelpers

  alias Phoenix.Flash
  alias Phoenix.Token
  alias Tymeslot.AppEnv
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Auth.UserSessionSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Workers.EmailWorker
  alias TymeslotWeb.Endpoint

  # Mirrors `Tymeslot.Auth.OAuth.SignupConfirmation`'s salt, to sign a stale
  # token; the expiry test checks that a fresh token with it is accepted.
  @confirmation_salt "oauth typed-email sign-up confirmation"

  @start_again "[data-testid='start-social-signup-again']"

  setup :setup_providers

  setup do
    with_scoped_config(:tymeslot, :enforce_legal_agreements, false)
  end

  describe "a typed email" do
    test "is confirmed by email before any account exists, then signs the owner in" do
      stub_github(%{"id" => 6001, "email" => nil, "name" => "Squatter?"}, [])

      conn = sign_in(build_conn(), "github")
      assert redirected_to(conn) == "/auth/complete-registration"

      conn = complete(conn, "typed@example.com")

      assert redirected_to(conn) == "/auth/verify-email"
      refute get_session(conn, :user_token)
      assert Flash.get(conn.assigns.flash, :info) =~ "Check your email"
      refute Repo.get_by(UserSchema, github_user_id: "6001")

      # Until the link is followed the identity is not linked to anything, so
      # signing in with it again simply asks for an email again.
      assert redirected_to(sign_in(build_conn(), "github")) == "/auth/complete-registration"

      # Opening the link creates nothing (a mail scanner may prefetch it)...
      token = confirmation_link("typed@example.com")
      page = conn |> recycle() |> get(~p"/auth/oauth/confirm/#{token}")
      assert html_response(page, 200) =~ "Create my account"
      refute Repo.get_by(UserSchema, github_user_id: "6001")

      # ...pressing its button creates the account, verified, and signs in.
      finished = follow(page, token)

      assert redirected_to(finished) == "/dashboard"
      assert get_session(finished, :user_token)
      assert Flash.get(finished.assigns.flash, :info) =~ "successfully signed up with GitHub"

      user = Repo.get_by!(UserSchema, github_user_id: "6001")
      assert user.email == "typed@example.com"
      assert user.verified_at

      # From then on, signing in with GitHub opens a session.
      login = sign_in(build_conn(), "github")
      assert redirected_to(login) == "/dashboard"
    end

    test "the account records the language of the browser the form was filled in" do
      stub_github(%{"id" => 6051, "email" => nil, "name" => "Klara"}, [])

      conn =
        build_conn()
        |> put_req_header("accept-language", "de")
        |> sign_in("github")
        |> complete("klara@example.com")

      # The browser names no language by the time the link is opened.
      conn
      |> recycle([])
      |> post(~p"/auth/oauth/confirm/#{confirmation_link("klara@example.com")}")

      assert %{detected_locale: "de", locale: nil} =
               Repo.get_by!(UserSchema, github_user_id: "6051")
    end

    test "a taken address is indistinguishable from a free one, now and at the next sign-in" do
      insert(:user, email: "taken-journey@example.com")

      outcomes =
        for {id, email} <- [{6003, "free@example.com"}, {6004, "taken-journey@example.com"}] do
          stub_github(%{"id" => id, "email" => nil}, [])
          conn = build_conn() |> sign_in("github") |> complete(email)

          next_sign_in = build_conn() |> sign_in("github") |> redirected_to()

          {redirected_to(conn), conn.assigns.flash, visible_session(conn, email), next_sign_in}
        end

      assert [same, same] = outcomes
      assert {"/auth/verify-email", _flash, session, "/auth/complete-registration"} = same

      assert session == %{
               "emailed_signup" => %{
                 provider: "github",
                 email: "EMAIL",
                 email_sent: true,
                 timestamp: 0
               }
             }

      refute Repo.get_by(UserSchema, github_user_id: "6003")
      refute Repo.get_by(UserSchema, github_user_id: "6004")

      # Only the mailboxes differ: a link for the free address, a notice for
      # the taken one's owner.
      assert confirmation_link("free@example.com")
      refute confirmation_link("taken-journey@example.com")

      assert [_notice] =
               all_enqueued(
                 worker: EmailWorker,
                 args: %{"action" => "send_signup_attempt_notice"}
               )
    end

    # The provider's own name for the generic one, as an operator sets it.
    for {provider, name} <- [{"github", "GitHub"}, {"google", "Google"}, {"oauth", "Beaver <ID>"}] do
      test "a mistyped #{provider} address is shown, and starting again sends a new link" do
        oauth_provider = AppEnv.get_env(:tymeslot, :oauth_provider, [])

        with_scoped_config(
          :tymeslot,
          :oauth_provider,
          Keyword.put(oauth_provider, :name, "Beaver <ID>")
        )

        stub_without_email(unquote(provider), "again-1")

        conn = build_conn() |> sign_in(unquote(provider)) |> complete("Mistpyed@example.com")
        assert redirected_to(conn) == "/auth/verify-email"

        # Reloading, or reconnecting after a while in the mail app, keeps it.
        for _visit <- 1..2 do
          {:ok, view, _html} = live(recycle(conn), ~p"/auth/verify-email")

          assert has_element?(view, "#auth-live p", "mistpyed@example.com")
          assert has_element?(view, @start_again, "Start again with #{unquote(name)}")
          refute has_element?(view, "button[phx-click='resend_verification']")
          refute has_element?(view, "[data-testid='start-signup-again']")
        end

        {:ok, view, _html} = live(recycle(conn), ~p"/auth/verify-email")

        assert {:error, {:redirect, %{to: again}}} =
                 view |> element(@start_again) |> render_click()

        assert again == "/auth/#{unquote(provider)}"

        conn = sign_in(recycle(conn), unquote(provider))
        assert redirected_to(conn) == "/auth/complete-registration"
        conn = complete(conn, "mistyped@example.com")

        {:ok, view, _html} = live(recycle(conn), redirected_to(conn))
        assert has_element?(view, "#auth-live p", "mistyped@example.com")
        assert confirmation_link("mistyped@example.com")
      end
    end

    for {style, type} <- [
          {"in lower case", &Function.identity/1},
          {"in capitals", &String.upcase/1},
          {"with a capital", &String.capitalize/1}
        ] do
      test "the verify screen is the same for a taken address typed #{style}" do
        insert(:user, email: "taken-screen@example.com")

        outcomes =
          for {id, email} <- [
                {6101, "free-screen@example.com"},
                {6102, "taken-screen@example.com"}
              ] do
            stub_github(%{"id" => id, "email" => nil}, [])
            conn = build_conn() |> sign_in("github") |> complete(unquote(type).(email))
            {:ok, view, _html} = live(recycle(conn), redirected_to(conn))

            {redirected_to(conn), view |> element("#auth-live") |> render() |> mask(email),
             view |> element("#app-flash-group") |> render(), visible_session(conn, email)}
          end

        assert [same, same] = outcomes
        assert {"/auth/verify-email", page, _flash, _session} = same
        assert page =~ "EMAIL"
      end
    end

    # The form refuses a space rather than trimming it, so it gets neither
    # address as far as the verify screen.
    test "a typed address with spaces around it is refused, taken or free" do
      insert(:user, email: "taken-spaces@example.com")

      outcomes =
        for {id, email} <- [{6111, "free-spaces@example.com"}, {6112, "taken-spaces@example.com"}] do
          stub_github(%{"id" => id, "email" => nil}, [])
          build_conn() |> sign_in("github") |> complete(" #{email} ") |> redirected_to()
        end

      assert ["/auth/complete-registration?error=invalid_email" = same, same] = outcomes
    end

    test "a password sign-up made after it shows its own address, taken or free" do
      insert(:user, email: "taken-after@example.com")
      stub_github(%{"id" => 6121, "email" => nil}, [])
      conn = build_conn() |> sign_in("github") |> complete("social-before@example.com")

      outcomes =
        for email <- ["free-after@example.com", "taken-after@example.com"] do
          {:ok, view, _html} = live(recycle(conn), ~p"/auth/signup")

          view
          |> form("#signup-form", %{
            "user" => %{"email" => email, "password" => "ValidPassword123!"}
          })
          |> render_submit()

          signed_up = assert_patch(view)
          assert has_element?(view, "button[phx-click='resend_verification']")
          shown = view |> element("#auth-live") |> render() |> mask(email)

          # A reload names no address, the social sign-up's least of all.
          {:ok, reloaded, _html} = live(recycle(conn), signed_up)
          assert has_element?(reloaded, "button[phx-click='resend_verification']")
          refute has_element?(reloaded, @start_again)

          {shown, signed_up, reloaded |> element("#auth-live") |> render()}
        end

      assert [same, same] = outcomes
      assert {shown, _signed_up, reloaded} = same
      assert shown =~ "EMAIL"
      refute shown =~ "social-before@example.com"
      refute reloaded =~ "social-before@example.com"
    end

    test "with the provider switched off since, it can only start again from the form" do
      stub_github(%{"id" => 6131, "email" => nil}, [])
      conn = build_conn() |> sign_in("github") |> complete("switched-off@example.com")
      with_scoped_config(:tymeslot, :social_auth, github_enabled: false)

      {:ok, view, _html} = live(recycle(conn), ~p"/auth/verify-email")

      refute has_element?(view, @start_again)
      refute has_element?(view, "button[phx-click='resend_verification']")
      assert has_element?(view, "[data-testid='start-signup-again']")
    end

    test "opening the verify screen directly names nobody and offers no provider" do
      {:ok, view, html} = live(build_conn(), ~p"/auth/verify-email")

      refute html =~ "Sent to"
      refute has_element?(view, @start_again)

      view |> element("button[phx-click='resend_verification']") |> render_click()
      assert_patch(view, ~p"/auth/login")
      assert render(view) =~ "Sign in to receive a new verification link."
    end

    test "a tampered or expired link creates nothing" do
      stub_github(%{"id" => 6005, "email" => nil}, [])
      conn = build_conn() |> sign_in("github") |> complete("expiring@example.com")
      token = confirmation_link("expiring@example.com")

      tampered = follow(conn, token <> "x")
      assert redirected_to(tampered) == "/auth/login"
      assert Flash.get(tampered.assigns.flash, :error) =~ "no longer valid"

      # The same claims, signed a day and an hour ago.
      {:ok, claims} =
        Token.verify(Endpoint, @confirmation_salt, token, max_age: 60)

      stale =
        Token.sign(Endpoint, @confirmation_salt, claims,
          signed_at: System.system_time(:second) - 25 * 60 * 60
        )

      expired = follow(conn, stale)
      assert redirected_to(expired) == "/auth/login"
      assert Flash.get(expired.assigns.flash, :error) =~ "no longer valid"
      refute Repo.get_by(UserSchema, github_user_id: "6005")

      # The genuine link still works, which shows the two above failed for
      # their own reasons.
      assert redirected_to(follow(conn, token)) == "/dashboard"
    end

    test "reusing the link once the account exists only points to sign-in" do
      stub_github(%{"id" => 6006, "email" => nil}, [])
      conn = build_conn() |> sign_in("github") |> complete("twice-clicked@example.com")
      token = confirmation_link("twice-clicked@example.com")

      assert redirected_to(follow(conn, token)) == "/dashboard"

      again = follow(conn, token)

      assert redirected_to(again) == "/auth/login"
      assert Flash.get(again.assigns.flash, :error) =~ "no longer valid"
      refute get_session(again, :user_token)
      assert Repo.aggregate(UserSchema, :count) == 1
    end

    test "an unverified account from before confirmation links gets the verify screen" do
      user =
        insert(:user,
          email: "legacy@example.com",
          provider: "github",
          github_user_id: "6002",
          password_hash: nil,
          verified_at: nil
        )

      stub_github(%{"id" => 6002, "email" => nil}, [])

      login = sign_in(build_conn(), "github")

      assert redirected_to(login) == "/auth/verify-email"
      refute get_session(login, :user_token)

      assert_enqueued(
        worker: EmailWorker,
        args: %{"action" => "send_email_verification", "user_id" => user.id}
      )
    end

    test "a sign-up whose link did not go out says so, taken or free" do
      insert(:user, email: "taken-limited@example.com")

      outcomes =
        for {id, octet, email} <- [
              {6211, 11, "free-limited@example.com"},
              {6212, 12, "taken-limited@example.com"}
            ] do
          ip = {203, 0, 113, octet}
          for _i <- 1..5, do: RateLimiter.check(:verification_ip, "203.0.113.#{octet}")
          stub_github(%{"id" => id, "email" => nil}, [])

          form = build_conn() |> sign_in("github") |> recycle()

          conn =
            post(%{form | remote_ip: ip}, ~p"/auth/complete", %{
              "auth" => %{"email" => email},
              "profile" => %{"full_name" => "Test User"}
            })

          {:ok, view, _html} = live(recycle(conn), redirected_to(conn))
          assert has_element?(view, "[data-testid='verification-email-not-sent']")
          assert has_element?(view, @start_again)

          {view |> element("#auth-live") |> render() |> mask(email),
           view |> element("#app-flash-group") |> render(), visible_session(conn, email)}
        end

      assert [same, same] = outcomes
      assert [] = all_enqueued(worker: EmailWorker)
    end
  end

  describe "a sign-up link opened in another browser" do
    # The providers' answers when an account shares no email: GitHub refuses
    # its list to a token without the scope, which whoever signs in can drop
    # from the authorise URL.
    for {provider, answer} <- [github: 7001, google: "g-7001", oauth: "sub-7001"] do
      test "never hands its reader an account the #{provider} sender can sign in to" do
        provider = unquote(to_string(provider))
        stub_without_email(provider, unquote(answer))

        build_conn() |> sign_in(provider) |> complete("mailbox-owner@example.com")
        token = confirmation_link("mailbox-owner@example.com")

        # The mailbox's owner, in their own browser, gets no button...
        page = get(build_conn(), ~p"/auth/oauth/confirm/#{token}")
        html = html_response(page, 200)
        refute html =~ "Create my account"
        assert html =~ ~s(href="/auth/oauth/confirm/#{token}/sign-in")

        # ...and posting to the link anyway only leads back to the page.
        posted = follow(page, token)
        assert redirected_to(posted) == "/auth/oauth/confirm/#{token}"
        refute get_session(posted, :user_token)

        assert Repo.aggregate(UserSchema, :count) == 0
      end
    end

    test "is refused after signing in with a different identity" do
      stub_without_email("github", 7002)
      build_conn() |> sign_in("github") |> complete("mailbox-owner2@example.com")
      token = confirmation_link("mailbox-owner2@example.com")

      stub_without_email("github", 7003)
      refused = sign_in_from_link(build_conn(), "github", token)

      assert redirected_to(refused) == "/auth/login"
      assert Flash.get(refused.assigns.flash, :error) =~ "different GitHub account"
      refute get_session(refused, :user_token)
      assert Repo.aggregate(UserSchema, :count) == 0

      # The link was only good for that one sign-in: the next one in this
      # browser is an ordinary one.
      assert refused |> recycle() |> sign_in("github") |> redirected_to() ==
               "/auth/complete-registration"
    end

    test "is refused at another provider's callback, even for the same id" do
      stub_without_email("google", "7004")
      build_conn() |> sign_in("google") |> complete("mailbox-owner3@example.com")
      token = confirmation_link("mailbox-owner3@example.com")

      start = get(build_conn(), ~p"/auth/oauth/confirm/#{token}/sign-in")
      %{"state" => state} = start |> redirected_to() |> authorise_params()

      stub_without_email("github", 7004)

      refused =
        start
        |> recycle()
        |> get("/auth/github/callback", %{"code" => "provider-code", "state" => state})

      assert redirected_to(refused) == "/auth/login"
      refute get_session(refused, :user_token)
      assert Repo.aggregate(UserSchema, :count) == 0
    end

    test "finishes the sign-up once they sign in with the same identity" do
      stub_without_email("github", 7005)
      build_conn() |> sign_in("github") |> complete("two-devices@example.com")
      token = confirmation_link("two-devices@example.com")

      finished = sign_in_from_link(build_conn(), "github", token)

      assert redirected_to(finished) == "/dashboard"
      assert get_session(finished, :user_token)
      assert Flash.get(finished.assigns.flash, :info) =~ "successfully signed up with GitHub"

      user = Repo.get_by!(UserSchema, github_user_id: "7005")
      assert user.email == "two-devices@example.com"
      assert user.verified_at
    end

    test "keeps that sign-in's ID token, for signing out at the provider" do
      sso = AppEnv.get_env(:tymeslot, :oauth_provider)
      logout_url = "https://sso.example.com/logout"
      with_scoped_config(:tymeslot, :oauth_provider, Keyword.put(sso, :logout_url, logout_url))
      stub_sso(%{"sub" => "sub-7007"}, %{"id_token" => "second-browser-id-token"})

      build_conn() |> sign_in("oauth") |> complete("two-browsers@example.com")
      assert Repo.all(UserSessionSchema) == []

      sign_in_from_link(build_conn(), "oauth", confirmation_link("two-browsers@example.com"))

      assert %{sign_in_provider: :oauth, oauth_id_token: "second-browser-id-token"} =
               Repo.one!(UserSessionSchema)
    end

    test "an ordinary sign-in started afterwards does not finish it" do
      stub_without_email("github", 7006)
      build_conn() |> sign_in("github") |> complete("abandoned@example.com")
      token = confirmation_link("abandoned@example.com")

      started = get(build_conn(), ~p"/auth/oauth/confirm/#{token}/sign-in")

      assert started |> recycle() |> sign_in("github") |> redirected_to() ==
               "/auth/complete-registration"

      assert Repo.aggregate(UserSchema, :count) == 0
    end

    test "limits how often one address may press a link's button or sign in from it" do
      press = fn -> post(build_conn(), ~p"/auth/oauth/confirm/nonsense") end
      sign_in = fn -> get(build_conn(), ~p"/auth/oauth/confirm/nonsense/sign-in") end

      for {request, limit} <- [{press, 6}, {sign_in, 10}] do
        within = for _attempt <- 1..limit, do: Flash.get(request.().assigns.flash, :error)
        assert Enum.reject(within, &(&1 =~ "no longer valid")) == []

        refused = request.()
        assert redirected_to(refused) == "/auth/login"
        assert Flash.get(refused.assigns.flash, :error) =~ "Too many registration attempts"
      end
    end

    test "says a link that is not one is no longer valid" do
      for path <- ["/auth/oauth/confirm/nonsense", "/auth/oauth/confirm/nonsense/sign-in"] do
        conn = get(build_conn(), path)
        assert redirected_to(conn) == "/auth/login"
        assert Flash.get(conn.assigns.flash, :error) =~ "no longer valid"
      end
    end
  end

  # What the session says about who signed up. Its cookie is signed, not
  # encrypted, so the visitor can read it. The address typed is masked in the
  # one form it may take, and the time is not the visitor's to compare.
  defp visible_session(conn, email) do
    session =
      conn
      |> get_session()
      |> Map.take([
        "user_token",
        "unverified_user_id",
        "unverified_user_email",
        "pending_oauth_registration",
        "emailed_signup"
      ])

    update_in(session["emailed_signup"], &%{&1 | email: mask(&1.email, email), timestamp: 0})
  end

  defp mask(text, email), do: String.replace(text, email, "EMAIL")

  # Presses the button of the emailed link in the browser `conn` left.
  defp follow(conn, token), do: conn |> recycle() |> post(~p"/auth/oauth/confirm/#{token}")

  # Follows the link's page to the provider and back.
  defp sign_in_from_link(conn, provider, token) do
    start = get(conn, ~p"/auth/oauth/confirm/#{token}/sign-in")
    %{"state" => state} = start |> redirected_to() |> authorise_params()

    start
    |> recycle()
    |> get("/auth/#{provider}/callback", %{"code" => "provider-code", "state" => state})
  end

  defp stub_without_email("github", id) do
    stub_provider(%{
      "/login/oauth/access_token" => %{"access_token" => "token", "token_type" => "bearer"},
      "/user" => %{"id" => id, "email" => nil},
      "/user/emails" => &send_resp(&1, 404, ~s({"message":"Not Found"}))
    })
  end

  defp stub_without_email("google", id), do: stub_google(%{"id" => id})
  defp stub_without_email("oauth", sub), do: stub_sso(%{"sub" => sub})
end
