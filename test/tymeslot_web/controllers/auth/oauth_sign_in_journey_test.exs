defmodule TymeslotWeb.OAuthSignInJourneyTest do
  @moduledoc """
  Social sign-in driven end to end through the router: the authorise redirect,
  the provider callback, the complete-registration form, and the email
  verification that follows it. Only the provider's HTTP endpoints are
  stubbed (`Tymeslot.Test.OAuthProviderStub`); state, PKCE, user creation and
  sessions are all real.
  """

  use TymeslotWeb.ConnCase, async: true

  @moduletag :auth
  @moduletag :controllers
  @moduletag :integration

  use Oban.Testing, repo: Tymeslot.Repo

  import ExUnit.CaptureLog, only: [capture_log: 1]
  import Phoenix.LiveViewTest
  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]
  import Tymeslot.Factory, only: [insert: 2]
  import Tymeslot.Test.OAuthProviderStub

  alias Ecto.Changeset
  alias Phoenix.Flash
  alias Phoenix.Token
  alias Tymeslot.AppEnv
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Emails.EmailScheduler.LinkArg
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Test.ClockHelpers
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Workers.DataRetentionWorker
  alias Tymeslot.Workers.EmailWorker
  alias TymeslotWeb.Endpoint

  # Mirrors `Tymeslot.Auth.OAuth.SignupConfirmation`'s salt, to sign a stale
  # token; the expiry test checks that a fresh token with it is accepted.
  @confirmation_salt "oauth typed-email sign-up confirmation"

  @start_again "[data-testid='start-social-signup-again']"
  @not_sent "[data-testid='verification-email-not-sent']"

  setup :setup_providers

  setup do
    with_scoped_config(:tymeslot, :enforce_legal_agreements, false)
  end

  describe "an email the provider has verified" do
    test "a GitHub primary verified email creates a verified account with a session" do
      stub_github(%{"id" => 5001, "name" => "Ada", "email" => nil}, [
        %{"email" => "old@example.com", "primary" => false, "verified" => true},
        %{"email" => "ada@example.com", "primary" => true, "verified" => true}
      ])

      conn = sign_in(build_conn(), "github")
      assert redirected_to(conn) == "/auth/complete-registration"

      conn = complete(conn)

      assert redirected_to(conn) == "/dashboard"
      assert get_session(conn, :user_token)

      user = Repo.get_by!(UserSchema, github_user_id: "5001")
      assert user.email == "ada@example.com"
      assert user.verified_at
    end

    test "a Google email with verified_email true creates a verified account" do
      stub_google(%{
        "id" => "g-1",
        "email" => "grace@example.com",
        "verified_email" => true,
        "name" => "Grace"
      })

      conn = build_conn() |> sign_in("google") |> complete()

      assert redirected_to(conn) == "/dashboard"
      assert Repo.get_by!(UserSchema, google_user_id: "g-1").verified_at
    end

    test "an SSO email with email_verified true creates a verified account" do
      stub_sso(%{"sub" => "sub-1", "email" => "sso@example.com", "email_verified" => true})

      conn = build_conn() |> sign_in("oauth") |> complete()

      assert redirected_to(conn) == "/dashboard"
      assert Repo.get_by!(UserSchema, provider: "oauth", provider_uid: "sub-1").verified_at
    end
  end

  describe "an email the provider has not verified" do
    test "Google verified_email false asks for an email and creates nothing yet" do
      stub_google(%{
        "id" => "g-2",
        "email" => "unconfirmed@example.com",
        "verified_email" => false
      })

      conn = build_conn() |> sign_in("google") |> complete("typed@example.com")

      assert redirected_to(conn) == "/auth/verify-email"
      refute get_session(conn, :user_token)
      refute Repo.get_by(UserSchema, google_user_id: "g-2")
      assert confirmation_link("typed@example.com")
    end

    test "SSO email_verified false asks for an email and creates nothing yet" do
      stub_sso(%{"sub" => "sub-2", "email" => "sso2@example.com", "email_verified" => false})

      conn = build_conn() |> sign_in("oauth") |> complete("sso2@example.com")

      assert redirected_to(conn) == "/auth/verify-email"
      refute get_session(conn, :user_token)
      refute Repo.get_by(UserSchema, provider_uid: "sub-2")
    end

    test "a GitHub email outside the verified list is not trusted" do
      stub_github(%{"id" => 5002, "email" => "public@example.com"}, [
        %{"email" => "public@example.com", "primary" => true, "verified" => false}
      ])

      conn = build_conn() |> sign_in("github") |> complete("public@example.com")

      assert redirected_to(conn) == "/auth/verify-email"
      refute Repo.get_by(UserSchema, github_user_id: "5002")
    end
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
  end

  describe "the verify screen when no email went out" do
    test "says so to an unverified account over its limit, until a resend goes out" do
      user =
        insert(:user,
          email: "limited@example.com",
          provider: "github",
          github_user_id: "6201",
          password_hash: nil,
          verified_at: nil
        )

      for _i <- 1..5, do: RateLimiter.check(:verification_user, user.id)
      stub_github(%{"id" => 6201, "email" => nil}, [])

      conn = sign_in(build_conn(), "github")
      assert redirected_to(conn) == "/auth/verify-email"
      assert [] = all_enqueued(worker: EmailWorker)

      # A reload keeps it, with the toast gone.
      for _visit <- 1..2 do
        {:ok, view, _html} = live(recycle(conn), ~p"/auth/verify-email")
        assert_not_sent(view, "limited@example.com")
      end

      {:ok, view, _html} = live(recycle(conn), ~p"/auth/verify-email")
      view |> element("button[phx-click='resend_verification']") |> render_click()

      # Still over the limit: the resend says so rather than claiming success.
      assert has_element?(view, "#app-flash-group-error", "verification emails per hour")
      assert_not_sent(view, "limited@example.com")
      assert [] = all_enqueued(worker: EmailWorker)

      RateLimiter.clear_bucket("email_verification:user:#{user.id}:1h")
      {:ok, view, _html} = live(recycle(conn), ~p"/auth/verify-email")
      view |> element("button[phx-click='resend_verification']") |> render_click()

      resent = assert_patch(view)
      assert_sent(view, "limited@example.com")
      assert_enqueued(worker: EmailWorker, args: %{"user_id" => user.id})

      {:ok, view, _html} = live(recycle(conn), resent)
      assert_sent(view, "limited@example.com")
    end

    test "says so when the email could not be queued, on the way in and on a resend" do
      insert(:user,
        email: "unqueued@example.com",
        provider: "github",
        github_user_id: "6202",
        password_hash: nil,
        verified_at: nil
      )

      stub_github(%{"id" => 6202, "email" => nil}, [])
      JobRefusal.refuse_inserts(JobRefusal.action("send_email_verification"))

      capture_log(fn ->
        conn = sign_in(build_conn(), "github")
        assert redirected_to(conn) == "/auth/verify-email"

        assert Flash.get(conn.assigns.flash, :error) =~
                 "We could not send a new verification link"

        {:ok, view, _html} = live(recycle(conn), ~p"/auth/verify-email")
        assert_not_sent(view, "unqueued@example.com")

        view |> element("button[phx-click='resend_verification']") |> render_click()

        assert has_element?(
                 view,
                 "#app-flash-group-error",
                 "We couldn't send you a verification email"
               )

        assert_not_sent(view, "unqueued@example.com")
      end)

      assert [] = all_enqueued(worker: EmailWorker)
    end

    test "sends an account verified on another device since to sign in" do
      user =
        insert(:user,
          email: "verified-since@example.com",
          provider: "github",
          github_user_id: "6203",
          password_hash: nil,
          verified_at: nil
        )

      for _i <- 1..5, do: RateLimiter.check(:verification_user, user.id)
      stub_github(%{"id" => 6203, "email" => nil}, [])
      conn = sign_in(build_conn(), "github")
      {:ok, view, _html} = live(recycle(conn), ~p"/auth/verify-email")
      assert_not_sent(view, "verified-since@example.com")

      user |> Changeset.change(verified_at: DateTime.utc_now(:second)) |> Repo.update!()
      view |> element("button[phx-click='resend_verification']") |> render_click()

      assert_patch(view, ~p"/auth/login")
      assert render(view) =~ "Your email has been successfully verified!"
      assert [] = all_enqueued(worker: EmailWorker)
    end

    test "says the same for a typed address, taken or free" do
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
          assert_not_sent(view, email)
          assert has_element?(view, @start_again)

          {view |> element("#auth-live") |> render() |> mask(email),
           view |> element("#app-flash-group") |> render(), visible_session(conn, email)}
        end

      assert [same, same] = outcomes
      assert [] = all_enqueued(worker: EmailWorker)
    end

    defp assert_not_sent(view, email) do
      assert has_element?(view, @not_sent, "We couldn't send you a verification email")
      refute has_element?(view, "#auth-live p", "We've just sent you a verification email")
      refute has_element?(view, "#auth-live p", email)
    end

    defp assert_sent(view, email) do
      refute has_element?(view, @not_sent)
      assert has_element?(view, "#auth-live p", "We've just sent you a verification email")
      assert has_element?(view, "#auth-live p", email)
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

  describe "an SSO account from before sign-in required a verified email" do
    test "survives the retention job and still signs in with registration closed" do
      with_scoped_config(:tymeslot, :registration_enabled, false)

      user =
        insert(:user,
          email: "sso-legacy@example.com",
          provider: "oauth",
          provider_uid: "sub-legacy",
          password_hash: nil,
          verified_at: nil,
          is_admin: true,
          inserted_at: DateTime.add(DateTime.utc_now(:second), -400, :day)
        )

      assert :ok = perform_job(DataRetentionWorker, %{})

      stub_sso(%{
        "sub" => "sub-legacy",
        "email" => "sso-legacy@example.com",
        "email_verified" => true
      })

      conn = sign_in(build_conn(), "oauth")

      assert get_session(conn, :user_token)
      assert Repo.reload!(user).verified_at
    end
  end

  describe "PKCE" do
    test "the token exchange proves possession of the verifier behind the challenge" do
      stub_github(%{"id" => 7001, "email" => nil}, [])

      start = get(build_conn(), ~p"/auth/github")
      params = start |> redirected_to(302) |> authorise_params()

      assert params["code_challenge_method"] == "S256"
      assert params["code_challenge"] =~ ~r/^[A-Za-z0-9_-]{43}$/

      start
      |> recycle()
      |> get(~p"/auth/github/callback", %{"code" => "c", "state" => params["state"]})

      assert_received {:provider_request, "POST", "/login/oauth/access_token", token_params,
                       "Basic " <> _client_credentials}

      verifier = token_params["code_verifier"]
      assert verifier =~ ~r/^[A-Za-z0-9_-]{43}$/

      assert Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false) ==
               params["code_challenge"]
    end
  end

  describe "the pending registration" do
    test "expires after 15 minutes" do
      stub_github(%{"id" => 8001, "email" => nil}, [])
      conn = sign_in(build_conn(), "github")

      ClockHelpers.freeze_clock(DateTime.add(DateTime.utc_now(), 16, :minute))
      conn = complete(conn, "late@example.com")

      assert redirected_to(conn) == "/auth/login"
      assert Flash.get(conn.assigns.flash, :error) =~ "expired"
      refute Repo.get_by(UserSchema, github_user_id: "8001")
    end

    test "is refused once the provider has been switched off" do
      stub_github(%{"id" => 8002, "email" => nil}, [])
      conn = sign_in(build_conn(), "github")

      social_auth = AppEnv.get_env(:tymeslot, :social_auth)

      with_scoped_config(
        :tymeslot,
        :social_auth,
        Keyword.put(social_auth, :github_enabled, false)
      )

      conn = complete(conn, "off@example.com")

      assert redirected_to(conn) == "/auth/login"
      assert Flash.get(conn.assigns.flash, :error) =~ "GitHub authentication is not available"
      refute Repo.get_by(UserSchema, github_user_id: "8002")
    end

    test "submitted twice signs the same account in both times" do
      stub_github(%{"id" => 8003, "email" => nil}, [
        %{"email" => "twice@example.com", "primary" => true, "verified" => true}
      ])

      form = sign_in(build_conn(), "github")

      first = complete(form)
      second = complete(form)

      assert redirected_to(first) == "/dashboard"
      assert redirected_to(second) == "/dashboard"
      assert get_session(second, :user_token)
      assert Repo.aggregate(UserSchema, :count) == 1

      # The second submission signed in; it did not sign anyone up.
      assert Flash.get(second.assigns.flash, :info) == "Successfully signed in with GitHub."
    end

    test "cuts a provider's name too long to store, which the visitor cannot correct" do
      stub_github(%{"id" => 8005, "name" => String.duplicate("é", 1_500)}, [
        %{"email" => "long-name@example.com", "primary" => true, "verified" => true}
      ])

      form = sign_in(build_conn(), "github")
      assert get_session(form, :pending_oauth_registration).name == String.duplicate("é", 255)

      assert form |> complete() |> redirected_to() == "/dashboard"
      assert Repo.get_by(UserSchema, github_user_id: "8005")
    end

    test "submitted twice with a typed email answers the same both times and creates nothing" do
      stub_github(%{"id" => 8004, "email" => nil}, [])

      form = sign_in(build_conn(), "github")

      first = complete(form, "twice-typed@example.com")
      second = complete(form, "twice-typed@example.com")

      assert redirected_to(first) == "/auth/verify-email"
      assert redirected_to(second) == "/auth/verify-email"
      refute get_session(second, :user_token)
      assert Flash.get(first.assigns.flash, :info) == Flash.get(second.assigns.flash, :info)
      assert Repo.aggregate(UserSchema, :count) == 0
    end
  end

  # Posts the complete-registration form from the conn the callback left.
  defp complete(conn, email \\ nil) do
    auth = if email, do: %{"email" => email}, else: %{}

    conn
    |> recycle()
    |> post(~p"/auth/complete", %{"auth" => auth, "profile" => %{"full_name" => "Test User"}})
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

  # The token in the newest sign-up confirmation link sent to `email`, or nil.
  defp confirmation_link(email) do
    jobs =
      all_enqueued(
        worker: EmailWorker,
        args: %{"action" => "send_social_signup_confirmation", "email" => email}
      )

    case jobs do
      [] ->
        nil

      [job | _older] ->
        {:ok, url} = LinkArg.fetch(job.args, "confirm_url")
        url |> URI.parse() |> Map.fetch!(:path) |> Path.basename()
    end
  end
end
