defmodule Tymeslot.Auth.OAuth.SignupConfirmationTest do
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :auth

  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]

  alias Tymeslot.Auth.OAuth.SignupConfirmation
  alias Tymeslot.Emails.EmailScheduler.LinkArg
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Test.OAuthProviderStub
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.UserRegisteredHookWorker

  defp oauth_data(email),
    do: %{email: email, provider_uid: "uid-#{email}", name: "Ada", terms_accepted: true}

  defp links(email) do
    all_enqueued(
      worker: EmailWorker,
      args: %{"action" => "send_social_signup_confirmation", "email" => email}
    )
  end

  test "spends the requesting address's verification allowance" do
    ip = "198.51.100.140"
    assert :sent = SignupConfirmation.request(:github, oauth_data("a@example.com"), %{}, ip: ip)

    remaining =
      Enum.count(1..10, fn _i -> RateLimiter.check(:verification_ip, ip) == :ok end)

    assert remaining == 4
  end

  test "reports the address limit, and sends nothing past it" do
    ip = "198.51.100.141"
    for _i <- 1..5, do: RateLimiter.check(:verification_ip, ip)

    assert :rate_limited =
             SignupConfirmation.request(:github, oauth_data("b@example.com"), %{}, ip: ip)

    assert [] = links("b@example.com")
  end

  test "caps links per recipient without changing the reply" do
    for _i <- 1..5, do: RateLimiter.check(:social_signup_confirmation, "c@example.com")

    assert :sent =
             SignupConfirmation.request(
               :github,
               oauth_data("c@example.com"),
               %{},
               ip: "198.51.100.142"
             )

    assert [] = links("c@example.com")
  end

  test "a token that is not one is an invalid link" do
    assert {:error, :invalid_link} =
             SignupConfirmation.confirm("not-a-token", {:browser, nil}, %{})

    assert {:error, :invalid_link} = SignupConfirmation.next_step("not-a-token", nil)
  end

  test "a link made without a browser is finished in none" do
    OAuthProviderStub.setup_providers(%{})

    :sent =
      SignupConfirmation.request(:github, oauth_data("d@example.com"), %{}, ip: "198.51.100.143")

    [job] = links("d@example.com")
    {:ok, url} = LinkArg.fetch(job.args, "confirm_url")
    token = Path.basename(url)

    assert {:ok, :github, :sign_in} = SignupConfirmation.next_step(token, nil)
    assert {:error, :not_holder} = SignupConfirmation.confirm(token, {:browser, nil}, %{})
  end

  # The link can be followed a day after the form was submitted, and which
  # terms the user was shown is decided by the form.
  describe "the moment the terms were accepted" do
    setup do
      OAuthProviderStub.setup_providers(%{})
      with_scoped_config(:tymeslot, :user_registered_hook, __MODULE__)
      :ok
    end

    test "reaches the registration hook from the form, not from the confirmation" do
      accepted_at = "2026-05-04T10:00:00.000000Z"

      data = Map.put(oauth_data("e@example.com"), :terms_accepted_at, accepted_at)

      assert %{"terms_accepted" => true, "terms_accepted_at" => ^accepted_at} =
               hook_metadata(data, "198.51.100.144")
    end

    test "is nil for a link that does not carry it" do
      assert %{"terms_accepted" => true, "terms_accepted_at" => nil} =
               hook_metadata(oauth_data("f@example.com"), "198.51.100.145")
    end
  end

  defp hook_metadata(oauth_data, ip) do
    :sent = SignupConfirmation.request(:github, oauth_data, %{}, ip: ip)
    [job] = links(oauth_data.email)
    {:ok, url} = LinkArg.fetch(job.args, "confirm_url")

    assert {:ok, :github, _user} =
             SignupConfirmation.confirm(
               Path.basename(url),
               {:identity, :github, oauth_data.provider_uid},
               %{}
             )

    assert [hook_job] = all_enqueued(worker: UserRegisteredHookWorker)
    hook_job.args["metadata"]
  end
end
