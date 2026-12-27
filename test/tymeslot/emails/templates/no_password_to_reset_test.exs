defmodule Tymeslot.Emails.Templates.NoPasswordToResetTest do
  use Tymeslot.DataCase, async: true
  @moduletag :emails
  @moduletag :auth

  alias Tymeslot.Emails.Templates.NoPasswordToReset

  import Tymeslot.EmailTestHelpers

  @sign_in_url "https://example.com/auth/login"

  describe "render/3" do
    test "names the provider the account signs in with and links to sign in" do
      html =
        NoPasswordToReset.render(build_user_data(%{}), "google", @sign_in_url).html_body

      assert html =~ "<html"
      assert html =~ "signs in with Google, so it has no password to reset"
      assert html =~ ~s(href="#{@sign_in_url}")
    end

    test "carries no password reset link" do
      html =
        NoPasswordToReset.render(build_user_data(%{}), "github", @sign_in_url).html_body

      refute html =~ "/auth/reset-password"
    end
  end

  describe "render/3 as text" do
    test "names GitHub for a GitHub account" do
      text =
        NoPasswordToReset.render(build_user_data(%{}), "github", @sign_in_url).text_body

      assert text =~ "signs in with GitHub"
      assert text =~ @sign_in_url
    end

    test "falls back to single sign-on for a generic provider" do
      text =
        NoPasswordToReset.render(build_user_data(%{}), "oauth", @sign_in_url).text_body

      assert text =~ "signs in with single sign-on"
    end

    test "is translated for the recipient's locale" do
      email =
        NoPasswordToReset.render(
          build_user_data(%{locale: "de"}),
          "google",
          @sign_in_url
        )

      text = email.text_body

      assert email.subject == "Ihr Tymeslot-Konto hat kein Passwort"

      assert text =~ "meldet sich jedoch über Google an"
    end
  end

  # Nothing the owner can sign in with is left: a button to the sign-in page
  # would lead nowhere.
  describe "render/3 without a provider to sign in with" do
    test "says the service is switched off and names who can help" do
      email = NoPasswordToReset.render(build_user_data(%{provider: "google"}), nil, @sign_in_url)

      for body <- [email.html_body, email.text_body] do
        assert body =~ "the sign-in service you signed up with has been switched off"
        assert body =~ "Only the operator of this Tymeslot instance can help"
        refute body =~ "Google"
        refute body =~ @sign_in_url
      end
    end

    test "is translated for the recipient's locale" do
      email = NoPasswordToReset.render(build_user_data(%{locale: "de"}), nil, @sign_in_url)

      refute email.text_body =~ "has been switched off"
      assert email.text_body =~ "Betreiber"
    end
  end
end
