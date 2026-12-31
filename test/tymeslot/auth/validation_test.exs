defmodule Tymeslot.Auth.ValidationTest do
  use Tymeslot.DataCase, async: true
  @moduletag :auth

  alias Tymeslot.Auth
  alias Tymeslot.Auth.Validation

  describe "validate_new_password_input/1" do
    test "rejects a password that fails the strength rules" do
      params = %{"password" => "short"}
      assert {:error, _reason} = Validation.validate_new_password_input(params)
    end
  end

  describe "terms_accepted?/1" do
    test "a checked box, and true, count as acceptance" do
      for value <- ["on", "true", true], do: assert(Validation.terms_accepted?(value))
    end

    test "anything else does not" do
      for value <- [nil, "", "false", false, "yes", 1],
          do: refute(Validation.terms_accepted?(value))
    end
  end

  describe "normalise_email/1" do
    test "gives a typed address the form a new account stores it in" do
      for typed <- [" Ada.Lovelace@Example.COM ", "Jo\u0308RG@example.com", "a0xDEAD@example.com"] do
        {:ok, account, _message} =
          Auth.register_user(
            %{"email" => typed, "password" => "ValidPassword123!", "terms_accepted" => "true"},
            ip: "192.0.2.63",
            via: :provisioning
          )

        assert Validation.normalise_email(typed) == account.email
      end
    end

    test "is nil for what no account could be stored under" do
      assert Enum.map(["", "   ", nil, %{}, <<255>>], &Validation.normalise_email/1) ==
               [nil, nil, nil, nil, nil]
    end
  end

  describe "validate_login_input/2" do
    test "accepts a well-formed email and a present password" do
      assert :ok = Validation.validate_login_input("user@example.com", "anything")
    end

    test "reports each field's problem at once, translated" do
      assert {:error, %{email: "Email is required", password: "Password is required"}} =
               Validation.validate_login_input("", "")
    end

    test "does not hold the email to the format rules, which govern new addresses" do
      assert :ok = Validation.validate_login_input(~s("legacy"@example.com), "anything")
    end

    test "refuses an email longer than any stored address" do
      overlong = String.duplicate("a", 250) <> "@example.com"

      assert {:error, %{email: message}} = Validation.validate_login_input(overlong, "anything")
      assert message =~ "maximum length"
    end

    test "refuses a password longer than login hashes" do
      assert {:error, %{password: "Password is too long"}} =
               Validation.validate_login_input("user@example.com", String.duplicate("a", 1025))
    end

    test "treats a missing password as required" do
      assert {:error, %{password: "Password is required"}} =
               Validation.validate_login_input("user@example.com", nil)
    end
  end
end
