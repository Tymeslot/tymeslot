defmodule TymeslotWeb.OAuthCompletionControllerTest do
  @moduledoc """
  `POST /auth/complete` against a real pending registration: the entry a
  provider callback leaves in the session. The full journey through the
  provider is in `TymeslotWeb.OAuthSignInJourneyTest`; this file covers the
  form's own rules.
  """

  use TymeslotWeb.ConnCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :auth
  @moduletag :controllers

  import Phoenix.LiveViewTest
  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]
  import Tymeslot.Factory, only: [insert: 2]
  import Tymeslot.Test.OAuthProviderStub, only: [setup_providers: 1]

  alias Phoenix.Flash
  alias Plug.Test
  alias Tymeslot.Auth
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.UserRegisteredHookWorker

  defmodule NoopHook do
    @spec on_user_registered(pos_integer(), map()) :: :ok
    def on_user_registered(_user_id, _metadata), do: :ok
  end

  defmodule RacedUserQueries do
    @spec get_user_by_email(String.t()) :: {:error, :not_found}
    def get_user_by_email(_email), do: {:error, :not_found}
  end

  # The `:oauth_completion` rate limit allows this many per IP per window.
  @completion_limit 6

  setup :setup_providers

  setup do
    with_scoped_config(:tymeslot, :enforce_legal_agreements, false)
  end

  describe "POST /auth/complete" do
    test "requires terms acceptance when enforced", %{conn: conn} do
      with_scoped_config(:tymeslot, :enforce_legal_agreements, true)

      conn = complete(conn, pending(), %{})

      assert redirected_to(conn) == "/auth/complete-registration?error=terms_not_accepted"
      refute Repo.get_by(UserSchema, github_user_id: "12345")
    end

    test "records accepted terms and creates the account", %{conn: conn} do
      with_scoped_config(:tymeslot, :enforce_legal_agreements, true)

      conn = complete(conn, pending(), %{"auth" => %{"terms_accepted" => "on"}})

      assert redirected_to(conn) == "/dashboard"
      assert Repo.get_by(UserSchema, github_user_id: "12345")
    end

    test "records the visitor's browser language on the new account", %{conn: conn} do
      conn |> put_req_header("accept-language", "de") |> complete(pending(), %{})

      assert %{detected_locale: "de", locale: nil} =
               Repo.get_by!(UserSchema, github_user_id: "12345")
    end

    test "announces the new account as a social sign-up from this client", %{conn: conn} do
      :ok = Auth.subscribe_to_user_registrations()
      with_scoped_config(:tymeslot, :enforce_legal_agreements, true)
      with_scoped_config(:tymeslot, :user_registered_hook, NoopHook)

      conn = %{conn | remote_ip: {203, 0, 113, 61}}
      complete(conn, pending(), %{"auth" => %{"terms_accepted" => "on"}})

      user = Repo.get_by!(UserSchema, github_user_id: "12345")
      user_id = user.id

      assert_receive {:user_registered, %{user_id: ^user_id, provider: "github"}}

      assert [hook_job] = all_enqueued(worker: UserRegisteredHookWorker)
      assert hook_job.args["user_id"] == user_id
      assert hook_job.args["metadata"]["source"] == "oauth_signup"
      assert hook_job.args["metadata"]["ip"] == "203.0.113.61"
      assert hook_job.args["metadata"]["terms_accepted"] == true
    end

    test "a display name too long to store comes back with the error beside the field, and creates no account",
         %{conn: conn} do
      conn =
        complete(conn, pending(), %{"profile" => %{"full_name" => String.duplicate("a", 256)}})

      assert redirected_to(conn) == "/auth/complete-registration?error=name_too_long"
      refute Repo.get_by(UserSchema, github_user_id: "12345")

      {:ok, view, _html} = live(recycle(conn), redirected_to(conn))

      assert has_element?(view, "#full-name[maxlength='255']")
      assert has_element?(view, "#full-name-error", "at most 255 characters")
    end

    test "a display name of exactly the longest length is stored", %{conn: conn} do
      name = String.duplicate("a", 255)
      conn = complete(conn, pending(), %{"profile" => %{"full_name" => name}})

      assert redirected_to(conn) == "/dashboard"
      user = Repo.get_by!(UserSchema, github_user_id: "12345")
      assert Repo.preload(user, :profile).profile.full_name == name
    end

    test "with a typed address, a display name too long is refused before any email is queued",
         %{conn: conn} do
      conn =
        complete(conn, pending(email: "", email_from_provider: false), %{
          "profile" => %{"full_name" => String.duplicate("a", 256)},
          "auth" => %{"email" => "typed-long-name@example.com"}
        })

      assert redirected_to(conn) == "/auth/complete-registration?error=name_too_long"
      refute_enqueued(worker: EmailWorker)
    end

    test "an empty email comes back to the form with the error beside the field", %{conn: conn} do
      conn = complete(conn, pending(email: "", email_from_provider: false), %{})

      {:ok, view, _html} = live(recycle(conn), redirected_to(conn))

      assert has_element?(view, "#complete-registration-form[novalidate]")
      assert has_element?(view, "#email-error", "Email address is required")
    end

    test "what the visitor typed comes back with the error", %{conn: conn} do
      with_scoped_config(:tymeslot, :enforce_legal_agreements, true)

      conn =
        complete(conn, pending(email: "", email_from_provider: false), %{
          "profile" => %{"full_name" => "Ada Lovelace"},
          "auth" => %{"terms_accepted" => "true", "email" => "not-an-email"}
        })

      {:ok, view, _html} = live(recycle(conn), redirected_to(conn))

      assert has_element?(view, "#email[value='not-an-email']")
      assert has_element?(view, "#full-name[value='Ada Lovelace']")
      assert has_element?(view, "#terms[checked]")
    end

    test "a typed throwaway address comes back with the error, and is sent nothing", %{conn: conn} do
      conn =
        complete(conn, pending(email: "", email_from_provider: false), %{
          "auth" => %{"email" => "someone@mailinator.com"}
        })

      {:ok, view, _html} = live(recycle(conn), redirected_to(conn))

      assert has_element?(view, "#email-error", "Please use a permanent email address.")
      assert has_element?(view, "#email[value='someone@mailinator.com']")
      assert all_enqueued(worker: EmailWorker) == []
    end

    test "a listed address the provider vouched for still gets its account", %{conn: conn} do
      conn = complete(conn, pending(email: "someone@mailinator.com"), %{})

      assert redirected_to(conn) == "/dashboard"
      assert %{email: "someone@mailinator.com"} = Repo.get_by(UserSchema, github_user_id: "12345")
    end

    test "unaccepted terms come back with the error beside the checkbox", %{conn: conn} do
      with_scoped_config(:tymeslot, :enforce_legal_agreements, true)

      conn = complete(conn, pending(), %{})

      {:ok, view, _html} = live(recycle(conn), redirected_to(conn))

      assert has_element?(view, "#complete-registration-terms-error", "must accept the terms")
    end

    test "fails if no email was typed", %{conn: conn} do
      conn = complete(conn, pending(email: "", email_from_provider: false), %{})

      assert redirected_to(conn) == "/auth/complete-registration?error=email_required"
      assert all_enqueued(worker: EmailWorker) == []
    end

    test "an error a field shows is not repeated in a toast", %{conn: conn} do
      with_scoped_config(:tymeslot, :enforce_legal_agreements, true)
      accepted = %{"terms_accepted" => "on"}

      refused = [
        {"#email-error", %{"auth" => accepted}},
        {"#email-error", %{"auth" => Map.put(accepted, "email", "not-an-email")}},
        {"#email-error", %{"auth" => Map.put(accepted, "email", "someone@mailinator.com")}},
        {"#complete-registration-terms-error", %{"auth" => %{"email" => "typed@example.com"}}},
        {"#full-name-error",
         %{
           "auth" => Map.put(accepted, "email", "typed@example.com"),
           "profile" => %{"full_name" => String.duplicate("a", 256)}
         }}
      ]

      for {field_error, params} <- refused do
        conn = complete(conn, pending(email: "", email_from_provider: false), params)
        {:ok, view, _html} = live(recycle(conn), redirected_to(conn))

        assert has_element?(view, field_error)
        refute has_element?(view, "#app-flash-group-error")
      end
    end

    # The provider's address is not on the form, so no field can carry what is
    # wrong with it.
    test "an error about the provider's own address is shown in a toast", %{conn: conn} do
      insert(:user, email: "taken-vouched@example.com")

      for {email, message} <- [
            {"taken-vouched@example.com", "This email is already registered."},
            {"not-an-address", "Please provide a valid email address."}
          ] do
        conn = complete(conn, pending(email: email), %{})
        {:ok, view, _html} = live(recycle(conn), redirected_to(conn))

        refute has_element?(view, "#email-error")
        assert has_element?(view, "#app-flash-group-error", message)
      end
    end

    # Another sign-up for the address commits after the lookup and before the
    # insert, so the account is refused by its changeset, which no field shows.
    test "a failure to create the account is shown in a toast", %{conn: conn} do
      insert(:user, email: "raced@example.com")
      with_scoped_config(:tymeslot, :user_queries_module, RacedUserQueries)

      conn =
        complete(conn, pending(email: "raced@example.com"), %{
          "profile" => %{"full_name" => "Ada Lovelace"}
        })

      assert redirected_to(conn) == "/auth/complete-registration?error=validation_failed"
      {:ok, view, _html} = live(recycle(conn), redirected_to(conn))

      assert has_element?(view, "#app-flash-group-error", "email address already exists")
      assert has_element?(view, "#full-name[value='Ada Lovelace']")
    end

    test "a typed address that is taken is answered like a free one" do
      owner = insert(:user, email: "taken-completion@example.com")

      outcomes =
        for {email, uid} <- [{"fresh@example.com", "111"}, {owner.email, "222"}] do
          conn =
            build_conn()
            |> Test.init_test_session(%{
              pending_oauth_registration:
                pending(email: "", email_from_provider: false, provider_uid: uid)
            })
            |> post(~p"/auth/complete", %{
              "auth" => %{"email" => email},
              "profile" => %{"full_name" => "New User"}
            })

          # The session cookie is signed, not encrypted, so what it carries is
          # visible to the visitor and has to match too.
          session = get_session(conn)

          {redirected_to(conn), conn.assigns.flash,
           Map.take(session, [
             "pending_oauth_registration",
             "unverified_user_id",
             "unverified_user_email"
           ])}
        end

      assert [same, same] = outcomes
      assert {"/auth/verify-email", _flash, %{}} = same

      # Neither got an account: the fresh address was sent a link to finish
      # signing up, and the taken one's owner the sign-up attempt notice.
      refute Repo.get_by(UserSchema, github_user_id: "111")
      refute Repo.get_by(UserSchema, github_user_id: "222")

      assert [_link] =
               all_enqueued(
                 worker: EmailWorker,
                 args: %{
                   "action" => "send_social_signup_confirmation",
                   "email" => "fresh@example.com"
                 }
               )

      assert [notice] =
               all_enqueued(
                 worker: EmailWorker,
                 args: %{"action" => "send_signup_attempt_notice"}
               )

      assert notice.args["user_id"] == owner.id
    end

    test "the notice to a taken address's owner shares the sign-up form's cap", %{conn: conn} do
      owner = insert(:user, email: "capped@example.com")
      for _i <- 1..5, do: RateLimiter.check(:signup_attempt_notice, owner.id)

      conn =
        conn
        |> Test.init_test_session(%{
          pending_oauth_registration: pending(email: "", email_from_provider: false)
        })
        |> post(~p"/auth/complete", %{"auth" => %{"email" => owner.email}})

      assert redirected_to(conn) == "/auth/verify-email"
      assert [] = all_enqueued(worker: EmailWorker)
    end

    test "redirects to login when no session data present", %{conn: conn} do
      conn = post(conn, ~p"/auth/complete", %{})

      assert redirected_to(conn) == "/auth/login"
      assert Flash.get(conn.assigns.flash, :error) =~ "Missing OAuth provider information"
    end

    test "refuses completions past the per-IP allowance", %{conn: conn} do
      for _attempt <- 1..@completion_limit, do: post(conn, ~p"/auth/complete", %{})

      conn = post(conn, ~p"/auth/complete", %{})

      assert redirected_to(conn) == "/auth/login"
      assert Flash.get(conn.assigns.flash, :error) =~ "Too many registration attempts"
    end

    test "names the generic provider by its display name", %{conn: conn} do
      pending = pending(provider: "oauth", provider_uid: "sub-12345")

      conn = complete(conn, pending, %{})

      assert redirected_to(conn) == "/dashboard"
      assert Repo.get_by!(UserSchema, provider: "oauth", provider_uid: "sub-12345").verified_at

      assert Flash.get(conn.assigns.flash, :info) ==
               "Welcome! You've successfully signed up with SSO."
    end

    test "clears the pending registration once the account exists", %{conn: conn} do
      conn = complete(conn, pending(), %{})

      assert redirected_to(conn) == "/dashboard"
      assert get_session(conn, :pending_oauth_registration) == nil
    end

    test "clears the session on an unsupported provider", %{conn: conn} do
      conn = complete(conn, pending(provider: "totally_unsupported"), %{})

      assert redirected_to(conn) == "/auth/login"
      assert Flash.get(conn.assigns.flash, :error) =~ "Unsupported OAuth provider"
      assert get_session(conn, :pending_oauth_registration) == nil
    end

    test "takes a provider-vouched email from the session, never the form", %{conn: conn} do
      conn =
        complete(conn, pending(), %{
          "auth" => %{"provider" => "google", "email" => "attacker@evil.com"}
        })

      assert redirected_to(conn) == "/dashboard"
      assert Repo.get_by!(UserSchema, github_user_id: "12345").email == "new@example.com"
      refute Repo.get_by(UserSchema, email: "attacker@evil.com")
    end

    test "redirects to login with an info flash when registration is disabled", %{conn: conn} do
      with_scoped_config(:tymeslot, :registration_enabled, false)

      conn = complete(conn, pending(), %{})

      assert redirected_to(conn) == "/auth/login"
      assert Flash.get(conn.assigns.flash, :info) =~ "Registration is currently disabled"
      refute Repo.get_by(UserSchema, github_user_id: "12345")
    end
  end

  # The entry `OAuthFlow` leaves for a GitHub sign-up whose verified email
  # GitHub supplied.
  defp pending(overrides \\ []) do
    Map.merge(
      %{
        provider: "github",
        email: "new@example.com",
        name: "New User",
        email_from_provider: true,
        provider_uid: "12345",
        created_at: System.system_time(:second)
      },
      Map.new(overrides)
    )
  end

  defp complete(conn, pending, params) do
    conn
    |> Test.init_test_session(%{pending_oauth_registration: pending})
    |> post(~p"/auth/complete", Map.put_new(params, "profile", %{"full_name" => "New User"}))
  end
end
