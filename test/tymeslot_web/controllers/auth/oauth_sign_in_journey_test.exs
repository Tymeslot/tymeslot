defmodule TymeslotWeb.OAuthSignInJourneyTest do
  @moduledoc """
  Social sign-in driven end to end through the router: the authorise redirect,
  the provider callback and the complete-registration form. Only the
  provider's HTTP endpoints are stubbed (`Tymeslot.Test.OAuthProviderStub`);
  state, PKCE, user creation and sessions are all real. What follows a typed
  email address is in `TymeslotWeb.OAuthSignupConfirmationJourneyTest`.
  """

  use TymeslotWeb.ConnCase, async: true

  @moduletag :auth
  @moduletag :controllers
  @moduletag :integration

  use Oban.Testing, repo: Tymeslot.Repo

  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]
  import Tymeslot.Factory, only: [insert: 2]
  import Tymeslot.Test.OAuthProviderStub
  import Tymeslot.Test.SocialSignupHelpers

  alias Phoenix.Flash
  alias Tymeslot.AppEnv
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Repo
  alias Tymeslot.Test.ClockHelpers
  alias Tymeslot.Workers.DataRetentionWorker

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

  describe "the prompt sent to the provider" do
    test "is the configured one, on every SSO sign-in" do
      configure_prompt("login")

      assert %{"prompt" => "login", "scope" => "openid email profile"} = authorise("oauth")
    end

    test "is left out when none is configured" do
      refute Map.has_key?(authorise("oauth"), "prompt")
    end

    test "leaves the named providers' own alone" do
      configure_prompt("login")

      assert authorise("google")["prompt"] == "select_account"
      refute Map.has_key?(authorise("github"), "prompt")
    end
  end

  defp configure_prompt(prompt) do
    sso = AppEnv.get_env(:tymeslot, :oauth_provider)
    with_scoped_config(:tymeslot, :oauth_provider, Keyword.put(sso, :prompt, prompt))
  end

  defp authorise(provider),
    do: build_conn() |> get("/auth/#{provider}") |> redirected_to() |> authorise_params()
end
