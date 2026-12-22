defmodule Tymeslot.Auth.RegistrationTest do
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :auth

  import Tymeslot.Test.AdminBootstrapHelpers, only: [reopen_admin_bootstrap: 1]

  alias Ecto.Changeset
  alias Tymeslot.Auth.{Registration, UserSchema, UserTokenQueries}
  alias Tymeslot.Repo
  alias Tymeslot.Security.Token
  alias Tymeslot.Workers.EmailWorker
  import Tymeslot.AuthTestHelpers, only: [isolated_request_opts: 0]
  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]
  import Tymeslot.Factory

  describe "registration security" do
    test "enforces strong password requirements" do
      conn = isolated_request_opts()

      weak_passwords = [
        # Too short
        "short",
        # No letters
        "12345678",
        # No numbers
        "password",
        # No special chars
        "Password1"
      ]

      Enum.each(weak_passwords, fn password ->
        params = %{
          "email" => "test#{System.unique_integer([:positive])}@example.com",
          "password" => password,
          "password_confirmation" => password,
          "name" => "Test"
        }

        assert {:error, :input, _changeset} = Registration.register_user(params, conn)
      end)
    end

    test "prevents duplicate accounts (case-insensitive)" do
      conn = isolated_request_opts()
      insert(:user, email: "existing@example.com")

      params = %{
        "email" => "EXISTING@EXAMPLE.COM",
        "password" => "ValidPassword123!",
        "password_confirmation" => "ValidPassword123!",
        "name" => "Duplicate",
        "terms_accepted" => "true"
      }

      # Answered exactly as a free address would be; the owner is told by email.
      assert {:existing_account, _message} = Registration.register_user(params, conn)
      assert Repo.aggregate(UserSchema, :count, :id) == 1
    end

    test "new accounts require email verification" do
      conn = isolated_request_opts()

      params = %{
        "email" => "new@example.com",
        "password" => "ValidPassword123!",
        "password_confirmation" => "ValidPassword123!",
        "name" => "New User",
        "terms_accepted" => "true"
      }

      {:ok, user, _conn} = Registration.register_user(params, conn)
      assert is_nil(user.verified_at)
    end
  end

  describe "a throwaway address" do
    setup do
      %{
        params: %{
          "email" => "someone@mailinator.com",
          "password" => "ValidPassword123!",
          "terms_accepted" => "true"
        }
      }
    end

    test "is refused beside the email field, creating and sending nothing", %{params: params} do
      for email <- ["someone@mailinator.com", "someone@mx.mailinator.com"] do
        assert {:error, :input, %{email: "Please use a permanent email address."}} =
                 Registration.register_user(%{params | "email" => email}, isolated_request_opts())
      end

      assert Repo.aggregate(UserSchema, :count, :id) == 0
      assert all_enqueued(worker: EmailWorker) == []
    end

    test "registers where the instance turns the check off", %{params: params} do
      with_scoped_config(:tymeslot, :block_disposable_emails, false)

      assert {:ok, %UserSchema{email: "someone@mailinator.com"}, _message} =
               Registration.register_user(params, isolated_request_opts())
    end
  end

  describe "oauth registration security" do
    test "oauth accounts cannot re-register with passwords" do
      oauth_user = insert(:user, email: "oauth@gmail.com", provider: "google", password_hash: nil)

      params = %{
        "email" => oauth_user.email,
        "password" => "ValidPassword123!",
        "password_confirmation" => "ValidPassword123!",
        "name" => "OAuth User",
        "terms_accepted" => "true"
      }

      assert {:existing_account, _message} =
               Registration.register_user(params, isolated_request_opts())

      assert Repo.aggregate(UserSchema, :count, :id) == 1
    end
  end

  describe "input sanitization" do
    test "trims the email; a name in the signup params is never persisted at all" do
      # Not an XSS/sanitisation assertion for `name`: create_user/1
      # hardcodes its attrs to email/password/terms, so `user.name` is nil
      # for every signup regardless of input. The `<script>` payload here is
      # a deliberate negative control — it proves nothing is silently
      # smuggled through an unvalidated key, not that anything is sanitised.
      params = %{
        "email" => "  safe@example.com  ",
        "password" => "ValidPassword123!",
        "password_confirmation" => "ValidPassword123!",
        "name" => "<script>alert('xss')</script>Safe Name",
        "terms_accepted" => "true"
      }

      {:ok, user, _session} =
        Registration.register_user(params, isolated_request_opts())

      assert user.email == "safe@example.com"
      assert is_nil(user.name)
    end
  end

  describe "the account is created under the address as typed" do
    # Strict sanitisation would strip the `0x<hex>` run and everything from
    # `--` onwards, registering the account (and mailing its verification
    # link) under a stranger's address.
    for address <- ["crypto0xabc@example.com", "jean--paul@example.com"] do
      test "#{address} is stored verbatim" do
        address = unquote(address)

        params = %{
          "email" => address,
          "password" => "ValidPassword123!",
          "password_confirmation" => "ValidPassword123!",
          "terms_accepted" => "true"
        }

        assert {:ok, user, _session} =
                 Registration.register_user(params, isolated_request_opts())

        assert user.email == address
        assert Repo.get!(UserSchema, user.id).email == address
      end
    end

    test "a near-identical existing account is not mistaken for the new one" do
      stranger = insert(:user, email: "crypto@example.com")

      params = %{
        "email" => "crypto0xabc@example.com",
        "password" => "ValidPassword123!",
        "password_confirmation" => "ValidPassword123!",
        "terms_accepted" => "true"
      }

      assert {:ok, user, _session} =
               Registration.register_user(params, isolated_request_opts())

      refute user.id == stranger.id
      assert user.email == "crypto0xabc@example.com"
    end
  end

  describe "an address outside the email grammar" do
    # Kept verbatim since sanitisation stopped rewriting addresses, so the
    # validator is the only thing standing between a header-shaped value and
    # the account it would be created under.
    for address <- ["attacker<victim@example.com", "\"quoted\"@example.com"] do
      test "#{address} is refused and no account is created" do
        params = %{
          "email" => unquote(address),
          "password" => "ValidPassword123!",
          "password_confirmation" => "ValidPassword123!",
          "terms_accepted" => "true"
        }

        assert {:error, :input, _errors} =
                 Registration.register_user(params, isolated_request_opts())

        assert Repo.aggregate(UserSchema, :count) == 0
      end
    end
  end

  describe "an expired pending email change elsewhere" do
    test "does not stop the address being registered" do
      squatter = insert(:user)

      {:ok, squatter} =
        UserTokenQueries.request_email_change(
          squatter,
          "parked@example.com",
          Token.generate()
        )

      squatter
      |> Changeset.change(
        email_change_sent_at: DateTime.add(DateTime.utc_now(:second), -(24 * 3600 + 60))
      )
      |> Repo.update!()

      params = %{
        "email" => "parked@example.com",
        "password" => "ValidPassword123!",
        "password_confirmation" => "ValidPassword123!",
        "terms_accepted" => "true"
      }

      assert {:ok, user, _session} =
               Registration.register_user(params, isolated_request_opts())

      assert user.email == "parked@example.com"
    end
  end

  describe "admin bootstrap" do
    setup :reopen_admin_bootstrap

    test "the first registered user is promoted to admin" do
      conn = isolated_request_opts()

      params = %{
        "email" => "first@example.com",
        "password" => "ValidPassword123!",
        "password_confirmation" => "ValidPassword123!",
        "name" => "First User",
        "terms_accepted" => "true"
      }

      assert {:ok, user, _message} = Registration.register_user(params, conn)
      assert user.is_admin, "Expected the first registered user to be promoted to admin"
    end

    test "a second registered user is not promoted to admin" do
      conn = isolated_request_opts()

      first_params = %{
        "email" => "first2@example.com",
        "password" => "ValidPassword123!",
        "password_confirmation" => "ValidPassword123!",
        "name" => "First User",
        "terms_accepted" => "true"
      }

      {:ok, _first, _flash} = Registration.register_user(first_params, conn)

      second_params = %{
        "email" => "second@example.com",
        "password" => "ValidPassword123!",
        "password_confirmation" => "ValidPassword123!",
        "name" => "Second User",
        "terms_accepted" => "true"
      }

      assert {:ok, second, _message} = Registration.register_user(second_params, conn)
      refute second.is_admin, "Expected the second registered user not to be promoted to admin"
    end
  end

  # The suite's own mailer adapter is the one that discards. An instance that
  # delivers is covered in `TymeslotWeb.AuthLiveFirstAccountTest`, since the
  # adapter cannot be overridden for one async test.
  describe "the first account when the instance discards email" do
    setup :reopen_admin_bootstrap

    test "is created verified, with no verification email" do
      assert {:ok, user, message} = sign_up("owner@example.com")

      assert Repo.reload!(user).verified_at
      assert message == "Account created successfully. You can now log in."
      refute_enqueued(worker: EmailWorker, args: %{"user_id" => user.id})
    end

    test "leaves the next account to verify its address" do
      {:ok, _owner, _message} = sign_up("owner@example.com")

      assert {:ok, next, message} = sign_up("next@example.com")

      refute Repo.reload!(next).verified_at
      assert message =~ "check your email"
      assert_enqueued(worker: EmailWorker, args: %{"user_id" => next.id})
    end

    defp sign_up(email) do
      Registration.register_user(
        %{"email" => email, "password" => "ValidPassword123!", "terms_accepted" => "true"},
        isolated_request_opts()
      )
    end
  end

  describe "password storage" do
    test "passwords are hashed before storage" do
      plain = "SecurePassword123!"

      params = %{
        "email" => "secure@example.com",
        "password" => plain,
        "password_confirmation" => plain,
        "name" => "User",
        "terms_accepted" => "true"
      }

      {:ok, user, _session} =
        Registration.register_user(params, isolated_request_opts())

      # Never store plaintext
      refute user.password_hash == plain
      assert String.starts_with?(user.password_hash, "$argon2id$")
    end
  end
end
