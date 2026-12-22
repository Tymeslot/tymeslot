defmodule Tymeslot.EmailSending.Google.ConnectTest do
  @moduledoc """
  Connects a Google account for sending, from the consent page to the saved
  identity, against a scripted Google. What every provider shares is covered by
  `Tymeslot.EmailSending.Microsoft.ConnectTest`.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :emails
  @moduletag :integration
  @moduletag :security

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.EmailSendingTestHelpers
  import Tymeslot.Test.OAuthProviderStub, only: [authorise_params: 1, stub_provider: 1]

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.{AccountConnection, SendingIdentitySchema}

  @token_path "/token"
  @send_path "/gmail/v1/users/me/messages/send"
  @send_scope "https://www.googleapis.com/auth/gmail.send"

  @claims %{"sub" => "google-sub-1", "email" => "holly@gmail.com", "name" => "Holly Host"}
  @tokens %{
    "access_token" => "granted-access-token",
    "refresh_token" => "granted-refresh-token",
    "expires_in" => 3600,
    "scope" => "openid #{@send_scope} https://www.googleapis.com/auth/userinfo.email"
  }

  setup :offer_google_sending

  setup do
    stub_google()
    %{owner: custom_sender_owner()}
  end

  describe "start/3" do
    test "asks Google for permission to send, and for nothing calendars use", %{owner: owner} do
      assert {:ok, "https://accounts.google.com/" <> _rest = url} =
               AccountConnection.start(:google, owner, recent_auth(owner))

      params = authorise_params(url)
      assert params["redirect_uri"] =~ ~r{/auth/google/sending/callback\z}
      assert params["code_challenge_method"] == "S256"

      assert params["scope"] |> String.split() |> Enum.sort() ==
               Enum.sort(["openid", "email", "profile", @send_scope])

      # Adding earlier grants would let the sending token read calendars.
      refute Map.has_key?(params, "include_granted_scopes")
    end

    # Without either, Google returns no refresh token to an account that has
    # agreed before.
    test "always asks for a refresh token", %{owner: owner} do
      {:ok, url} = AccountConnection.start(:google, owner, recent_auth(owner))
      params = authorise_params(url)

      assert params["access_type"] == "offline"
      assert "consent" in String.split(params["prompt"])
    end

    test "does not suggest the address of a connected Microsoft account", %{owner: owner} do
      saved_microsoft_identity(owner)
      {:ok, url} = AccountConnection.start(:google, owner, recent_auth(owner))
      refute Map.has_key?(authorise_params(url), "login_hint")
    end

    test "is refused while the instance does not offer the method", %{owner: owner} do
      with_scoped_config(:tymeslot,
        custom_sender_google_enabled: false,
        custom_sender_microsoft_enabled: true
      )

      assert {:error, :method_unavailable} =
               AccountConnection.start(:google, owner, recent_auth(owner))
    end
  end

  describe "complete/4" do
    test "sends a test as the account, then saves it switched on", %{owner: owner} do
      assert {:ok, settings} = connect(owner)

      assert %{method: :google, enabled: true, credentials_configured: true} = settings
      assert {settings.from_name, settings.from_address} == {"Holly Host", "holly@gmail.com"}

      assert_received {:provider_request, "POST", @token_path, exchange, nil}

      assert %{
               "grant_type" => "authorization_code",
               "client_id" => "google-client",
               "code_verifier" => _verifier
             } = exchange

      assert_received {:provider_request, "POST", @send_path, _params,
                       "Bearer granted-access-token"}

      assert_received {:sent, mime}
      assert mime =~ ~r/^To: #{Regex.escape(owner.email)}/m
      assert mime =~ ~r/^From: .*<holly@gmail\.com>/m
      assert mime =~ "Google account can now send your booking emails"

      stored = identity(owner)
      assert stored.provider_account_id == "google-sub-1"

      assert SendingIdentitySchema.decrypt_token(stored, :refresh_token) ==
               {:ok, "granted-refresh-token"}
    end

    for {name, overrides, reason} <- [
          {"an unticked permission to send",
           [tokens: %{"scope" => "openid https://www.googleapis.com/auth/userinfo.email"}],
           :permission_not_granted},
          {"a grant without a refresh token", [tokens: %{"refresh_token" => nil}],
           :permission_not_granted},
          {"an account without an address", [claims: %{"email" => nil}], :no_mailbox},
          {"a reply without an id token", [tokens: %{"id_token" => nil}], :connect_failed},
          {"an account without Gmail",
           [send: {400, "failedPrecondition", "Mail service not enabled"}], :no_mailbox}
        ] do
      test "#{name} leaves nothing saved", %{owner: owner} do
        stub_google(unquote(Macro.escape(overrides)))

        assert {:error, unquote(reason)} = connect(owner)
        assert Repo.get_by(SendingIdentitySchema, user_id: owner.id) == nil
      end
    end

    test "a flow started for Microsoft does not connect Google", %{owner: owner} do
      offer_microsoft_sending()

      with_scoped_config(:tymeslot,
        outlook_oauth: [
          client_id: "microsoft-client",
          client_secret: "microsoft-secret",
          state_secret: "google-state-secret"
        ]
      )

      {:ok, url} = AccountConnection.start(:microsoft, owner, recent_auth(owner))

      assert {:error, :flow_not_found} =
               AccountConnection.complete(:google, "code", authorise_params(url)["state"], owner)
    end
  end

  test "each account is offered by its own switch and OAuth client" do
    assert EmailSending.offered_accounts() == [:google]

    offer_microsoft_sending()
    assert EmailSending.offered_accounts() == [:google, :microsoft]

    with_scoped_config(:tymeslot, google_oauth: [state_secret: "state-secret"])
    with_scoped_system_env(%{"GOOGLE_CLIENT_ID" => nil, "GOOGLE_CLIENT_SECRET" => nil})
    assert EmailSending.offered_accounts() == [:microsoft]
  end

  defp connect(owner) do
    {:ok, url} = AccountConnection.start(:google, owner, recent_auth(owner))
    AccountConnection.complete(:google, "code", authorise_params(url)["state"], owner)
  end

  defp identity(owner), do: Repo.get_by!(SendingIdentitySchema, user_id: owner.id)

  defp stub_google(overrides \\ []) do
    test_pid = self()
    claims = Map.merge(@claims, overrides[:claims] || %{})

    stub_provider(%{
      @token_path =>
        @tokens
        |> Map.put("id_token", id_token(claims))
        |> Map.merge(overrides[:tokens] || %{}),
      @send_path => fn conn ->
        %{"raw" => raw} = Jason.decode!(conn.assigns.raw_body)
        send(test_pid, {:sent, Base.url_decode64!(raw)})

        case overrides[:send] do
          nil ->
            ReqTest.json(conn, %{"id" => "message-1"})

          {status, reason, message} ->
            conn
            |> Conn.put_status(status)
            |> ReqTest.json(%{
              "error" => %{"errors" => [%{"reason" => reason}], "message" => message}
            })
        end
      end
    })
  end
end
