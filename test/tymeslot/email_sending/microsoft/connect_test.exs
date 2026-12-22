defmodule Tymeslot.EmailSending.Microsoft.ConnectTest do
  @moduledoc """
  Connects a Microsoft account for sending, from the consent page to the saved
  identity, against a scripted Microsoft: what is asked for, what is tested
  before anything is saved, and that a failed connection changes nothing.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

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
  alias Tymeslot.Integrations.Calendar.OAuth, as: CalendarOAuth
  alias Tymeslot.Integrations.Calendar.Outlook.OAuthHelper
  alias Tymeslot.Workers.EmailWorker

  @token_path "/common/oauth2/v2.0/token"
  @me_path "/v1.0/me"
  @send_path "/v1.0/me/sendMail"

  @tokens %{
    "access_token" => "granted-access-token",
    "refresh_token" => "granted-refresh-token",
    "expires_in" => 3600,
    "scope" => "https://graph.microsoft.com/Mail.Send https://graph.microsoft.com/User.Read"
  }
  @account %{
    "id" => "account-1",
    "mail" => "host@example.com",
    "userPrincipalName" => "host@tenant.onmicrosoft.com",
    "displayName" => "Holly Host"
  }

  @smtp %{
    "host" => "smtp.example.com",
    "username" => "smtp-login",
    "password" => "smtp-secret",
    "from_address" => "bookings@example.com",
    "from_name" => "Bookings"
  }

  setup :offer_microsoft_sending

  setup do
    owner = custom_sender_owner()
    stub_microsoft()
    %{owner: owner}
  end

  describe "start/3" do
    test "asks Microsoft for permission to send, and for nothing calendars use", %{owner: owner} do
      assert {:ok, "https://login.microsoftonline.com/" <> _rest = url} =
               AccountConnection.start(:microsoft, owner, recent_auth(owner))

      params = authorise_params(url)
      assert params["redirect_uri"] =~ ~r{/auth/outlook/sending/callback\z}
      assert params["code_challenge_method"] == "S256"

      assert params["scope"] |> String.split() |> Enum.sort() == [
               "https://graph.microsoft.com/Mail.Send",
               "https://graph.microsoft.com/User.Read",
               "offline_access"
             ]
    end

    test "suggests the account already connected", %{owner: owner} do
      saved_microsoft_identity(owner)
      {:ok, url} = AccountConnection.start(:microsoft, owner, recent_auth(owner))
      assert authorise_params(url)["login_hint"] == "host@example.com"
    end

    test "needs a recent sign-in", %{owner: owner} do
      assert {:error, :reauthentication_required} =
               AccountConnection.start(:microsoft, owner, session_token: nil)
    end

    test "needs the owner's acknowledgement" do
      owner = insert(:user)

      assert {:error, :not_acknowledged} =
               AccountConnection.start(:microsoft, owner, recent_auth(owner))
    end

    test "needs a verified account" do
      owner = custom_sender_owner(verified_at: nil)

      assert {:error, :unverified_user} =
               AccountConnection.start(:microsoft, owner, recent_auth(owner))
    end

    test "is refused while the instance does not offer the method", %{owner: owner} do
      with_scoped_config(:tymeslot, custom_sender_microsoft_enabled: false)

      assert {:error, :method_unavailable} =
               AccountConnection.start(:microsoft, owner, recent_auth(owner))
    end
  end

  describe "complete/4" do
    test "sends a test as the account, then saves it switched on", %{owner: owner} do
      assert {:ok, settings} = connect(owner)

      assert %{method: :microsoft, enabled: true, credentials_configured: true} = settings
      assert {settings.from_name, settings.from_address} == {"Holly Host", "host@example.com"}

      assert_received {:provider_request, "POST", @token_path, exchange, nil}
      assert %{"grant_type" => "authorization_code", "code_verifier" => _verifier} = exchange
      assert_received {:provider_request, "GET", @me_path, _params, "Bearer granted-access-token"}
      assert_received {:sent, mime}
      assert mime =~ ~r/^To: #{Regex.escape(owner.email)}/m
      assert mime =~ ~r/^From: .*<host@example\.com>/m

      stored = identity(owner)
      assert stored.provider_account_id == "account-1"
      assert stored.tested_revision == stored.revision

      assert SendingIdentitySchema.decrypt_token(stored, :refresh_token) ==
               {:ok, "granted-refresh-token"}

      assert [%{args: %{"change" => "added"}}] = notices(owner)
    end

    test "replaces an SMTP identity, credentials included, with one notice", %{owner: owner} do
      smtp = saved_smtp_settings(owner, @smtp, enabled: true)

      assert {:ok, %{method: :microsoft}} = connect(owner)

      stored = identity(owner)
      assert stored.id == smtp.id
      assert stored.revision == smtp.revision + 1

      assert %{host: nil, port: nil, username_encrypted: nil, password_encrypted: nil} = stored
      assert [%{args: %{"change" => "updated"}}] = notices(owner)
    end

    test "reconnecting the same account clears its failure and stores new tokens",
         %{owner: owner} do
      saved_microsoft_identity(owner,
        provider_account_id: "account-1",
        last_error: "reconnect_required",
        last_failed_at: DateTime.utc_now(),
        enabled: false
      )

      assert {:ok, %{enabled: true, last_error: nil}} = connect(owner)

      assert SendingIdentitySchema.decrypt_token(identity(owner), :access_token) ==
               {:ok, "granted-access-token"}

      assert [%{args: %{"change" => "updated"}}] = notices(owner)
    end

    for {name, overrides, reason} <- [
          {"a refused test message", [send: {403, "ErrorAccessDenied"}], :delivery_failed},
          {"a grant without permission to send",
           [tokens: %{"scope" => "https://graph.microsoft.com/User.Read"}],
           :permission_not_granted},
          {"a grant without a refresh token", [tokens: %{"refresh_token" => nil}],
           :permission_not_granted},
          {"an account without an address",
           [account: %{"mail" => nil, "userPrincipalName" => nil}], :no_mailbox},
          {"an account whose sign-in name is no address",
           [account: %{"mail" => nil, "userPrincipalName" => "holly"}], :no_mailbox}
        ] do
      test "#{name} leaves the working identity as it was", %{owner: owner} do
        before = owner |> saved_smtp_settings(@smtp, enabled: true) |> Repo.reload!()
        stub_microsoft(unquote(Macro.escape(overrides)))

        assert {:error, unquote(reason)} = connect(owner)
        assert identity(owner) == before
        assert notices(owner) == []
      end
    end

    test "an account without a mailbox address sends from its sign-in name", %{owner: owner} do
      stub_microsoft(
        account: %{"mail" => nil, "userPrincipalName" => "host@outlook.com", "displayName" => nil}
      )

      assert {:ok, settings} = connect(owner)

      assert {settings.from_name, settings.from_address} ==
               {"host@outlook.com", "host@outlook.com"}
    end

    test "a name Microsoft allows but a header does not is brought within it", %{owner: owner} do
      stub_microsoft(account: %{"displayName" => "Holly\r\nHost" <> String.duplicate("é", 200)})

      assert {:ok, %{from_name: "Holly  Host" <> _rest = name}} = connect(owner)
      assert byte_size(name) <= 255
      assert String.valid?(name)
    end

    test "a callback completes once", %{owner: owner} do
      {:ok, url} = AccountConnection.start(:microsoft, owner, recent_auth(owner))
      state = authorise_params(url)["state"]

      assert {:ok, _settings} = AccountConnection.complete(:microsoft, "code", state, owner)

      assert {:error, :flow_not_found} =
               AccountConnection.complete(:microsoft, "code", state, owner)
    end

    test "a flow started by someone else completes nothing", %{owner: owner} do
      other = custom_sender_owner()
      {:ok, url} = AccountConnection.start(:microsoft, other, recent_auth(other))

      assert {:error, :state_user_mismatch} =
               AccountConnection.complete(
                 :microsoft,
                 "code",
                 authorise_params(url)["state"],
                 owner
               )

      refute_received {:provider_request, _method, _path, _params, _authorization}
    end

    test "a code asked for by the calendar does not connect sending", %{owner: owner} do
      with_scoped_config(:tymeslot, outlook_calendar_oauth_helper: OAuthHelper)
      {:ok, url} = CalendarOAuth.initiate(:outlook, owner.id, recent_auth(owner))

      assert {:error, :flow_not_found} =
               AccountConnection.complete(
                 :microsoft,
                 "code",
                 authorise_params(url)["state"],
                 owner
               )
    end

    test "an identity saved while the test ran wins", %{owner: owner} do
      stub_microsoft(on_send: fn -> saved_smtp_settings(owner, @smtp) end)

      assert {:error, :stale} = connect(owner)
      assert identity(owner).method == :smtp
    end

    test "an identity switched off while the test ran stays off, with its own tokens",
         %{owner: owner} do
      connected = saved_microsoft_identity(owner, refresh_token: "earlier-refresh-token")

      stub_microsoft(
        on_send: fn ->
          {:ok, _off} = EmailSending.disable_settings(owner, version(connected))
        end
      )

      assert {:error, :stale} = connect(owner)

      stored = identity(owner)
      assert {stored.enabled, stored.revision} == {false, connected.revision + 1}

      assert SendingIdentitySchema.decrypt_token(stored, :refresh_token) ==
               {:ok, "earlier-refresh-token"}
    end

    test "an identity deleted while the test ran stays deleted", %{owner: owner} do
      connected = saved_microsoft_identity(owner)

      stub_microsoft(
        on_send: fn -> :ok = EmailSending.delete_settings(owner, version(connected)) end
      )

      assert {:error, :stale} = connect(owner)
      assert Repo.get_by(SendingIdentitySchema, user_id: owner.id) == nil
    end

    test "losing access between start and callback connects nothing", %{owner: owner} do
      {:ok, url} = AccountConnection.start(:microsoft, owner, recent_auth(owner))
      with_scoped_config(:tymeslot, custom_sender_enabled: false)

      assert {:error, :feature_disabled} =
               AccountConnection.complete(
                 :microsoft,
                 "code",
                 authorise_params(url)["state"],
                 owner
               )

      assert Repo.get_by(SendingIdentitySchema, user_id: owner.id) == nil
    end
  end

  test "SMTP settings over a connected account need their own credentials", %{owner: owner} do
    saved_microsoft_identity(owner)

    attrs =
      Map.merge(@smtp, %{
        "port" => "587",
        "security" => "starttls",
        "username" => "",
        "password" => ""
      })

    assert {:ok, %{valid?: false} = changeset} = EmailSending.change_settings(owner, attrs)

    assert %{
             username: [_username_error | _more_username],
             password: [_password_error | _more_password]
           } =
             errors_on(changeset)
  end

  test "a connected account can be switched off and on again without reconnecting",
       %{owner: owner} do
    {:ok, settings} = connect(owner)

    assert {:ok, %{enabled: false} = off} =
             EmailSending.disable_settings(owner, version(settings))

    assert {:ok, %{enabled: true}} =
             EmailSending.enable_settings(owner, version(off), recent_auth(owner))
  end

  test "an account cannot be switched on where the method is not offered", %{owner: owner} do
    connected = saved_microsoft_identity(owner, enabled: false)
    with_scoped_config(:tymeslot, custom_sender_microsoft_enabled: false)

    assert {:error, :method_unavailable} =
             EmailSending.enable_settings(owner, version(connected), recent_auth(owner))

    refute identity(owner).enabled
  end

  defp connect(owner) do
    {:ok, url} = AccountConnection.start(:microsoft, owner, recent_auth(owner))
    AccountConnection.complete(:microsoft, "code", authorise_params(url)["state"], owner)
  end

  defp version(settings), do: {settings.id, settings.revision}

  defp identity(owner), do: Repo.get_by!(SendingIdentitySchema, user_id: owner.id)

  defp notices(owner) do
    all_enqueued(
      worker: EmailWorker,
      args: %{"action" => "send_custom_sender_changed", "user_id" => owner.id}
    )
  end

  defp stub_microsoft(overrides \\ []) do
    test_pid = self()

    stub_provider(%{
      @token_path => Map.merge(@tokens, overrides[:tokens] || %{}),
      @me_path => Map.merge(@account, overrides[:account] || %{}),
      @send_path => fn conn ->
        send(test_pid, {:sent, Base.decode64!(conn.assigns.raw_body)})
        if overrides[:on_send], do: overrides[:on_send].()

        case overrides[:send] do
          nil ->
            Conn.send_resp(conn, 202, "")

          {status, code} ->
            conn
            |> Conn.put_status(status)
            |> ReqTest.json(%{"error" => %{"code" => code}})
        end
      end
    })
  end
end
