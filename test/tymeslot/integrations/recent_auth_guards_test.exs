defmodule Tymeslot.Integrations.RecentAuthGuardsTest do
  @moduledoc """
  Every context entry point that connects, reconnects or repoints a calendar
  or video integration refuses a session whose sign-in is no longer recent,
  with `{:error, :reauthentication_required}`, and leaves nothing behind: no
  row written, no OAuth flow started.

  Each refusal is set up so that, without the guard, the call would go on to
  succeed or reach a provider, so removing a guard turns its test red.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :integrations
  @moduletag :security

  import Mox
  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Creation
  alias Tymeslot.Integrations.Calendar.Exchange.Creation, as: ExchangeCreation
  alias Tymeslot.Integrations.Calendar.Management
  alias Tymeslot.Integrations.Calendar.OAuth
  alias Tymeslot.Integrations.Calendar.Reconnection
  alias Tymeslot.Integrations.Shared.OAuth.PendingFlowSchema
  alias Tymeslot.Integrations.Video
  alias Tymeslot.Integrations.Video.VideoIntegrationSchema
  alias Tymeslot.Security.Encryption

  setup :verify_on_exit!

  setup do
    %{user: insert(:user)}
  end

  # A token for a session that signed in an hour ago: still valid, no longer
  # recent.
  defp lapsed_auth(user) do
    token = recent_session_token(user)
    age_sessions(user)
    [session_token: token]
  end

  defp pending_flows(user),
    do: Repo.all(from f in PendingFlowSchema, where: f.user_id == ^user.id)

  describe "calendar OAuth" do
    # No helper expectation is set, so a call that got past the guard would
    # reach an unexpected mock and come back as a setup error instead.
    test "initiate/3 starts no flow", %{user: user} do
      for opts <- [lapsed_auth(user), []] do
        assert OAuth.initiate(:google, user.id, opts) == {:error, :reauthentication_required}
      end

      assert pending_flows(user) == []
    end

    test "initiate_reconnect/3 starts no flow", %{user: user} do
      integration = insert(:calendar_integration, user: user, provider: "google")

      assert OAuth.initiate_reconnect(user.id, integration.id, lapsed_auth(user)) ==
               {:error, :reauthentication_required}

      assert pending_flows(user) == []
    end

    test "initiate_scope_upgrade/3 starts no flow", %{user: user} do
      integration =
        insert(:calendar_integration,
          user: user,
          provider: "outlook",
          provider_account_email: "alice@example.com"
        )

      assert OAuth.initiate_scope_upgrade(user.id, integration.id, lapsed_auth(user)) ==
               {:error, :reauthentication_required}

      assert pending_flows(user) == []
    end
  end

  describe "connecting a calendar with credentials" do
    @propfind """
    <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
      <D:response>
        <D:href>/calendars/alice/personal/</D:href>
        <D:propstat>
          <D:prop>
            <D:displayname>Personal</D:displayname>
            <D:resourcetype><D:collection/><C:calendar/></D:resourcetype>
          </D:prop>
          <D:status>HTTP/1.1 200 OK</D:status>
        </D:propstat>
      </D:response>
    </D:multistatus>
    """

    @find_folder """
    <?xml version="1.0" encoding="utf-8"?>
    <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"
                xmlns:m="http://schemas.microsoft.com/exchange/services/2006/messages">
      <s:Body>
        <m:FindFolderResponse>
          <m:ResponseMessages>
            <m:FindFolderResponseMessage ResponseClass="Success">
              <m:ResponseCode>NoError</m:ResponseCode>
            </m:FindFolderResponseMessage>
          </m:ResponseMessages>
        </m:FindFolderResponse>
      </s:Body>
    </s:Envelope>
    """

    # The server answers as a working one would, so only the guard stands
    # between the submission and a saved integration.
    test "CalDAV create_with_validation/3 saves nothing", %{user: user} do
      stub(Tymeslot.HTTPClientMock, :request, fn :propfind, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 207, body: @propfind}}
      end)

      params = %{
        "name" => "Lapsed CalDAV",
        "provider" => "caldav",
        "url" => "https://caldav.example.com",
        "username" => "alice",
        "password" => "secret",
        "calendar_paths" => ""
      }

      assert Creation.create_with_validation(user.id, params, lapsed_auth(user)) ==
               {:error, :reauthentication_required}

      assert Management.list_calendar_integrations(user.id) == []
    end

    test "Exchange create_with_validation/3 saves nothing", %{user: user} do
      stub(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 200, body: @find_folder}}
      end)

      params = %{
        "name" => "Lapsed Exchange",
        "provider" => "exchange",
        "url" => "https://mail.example.com/EWS/Exchange.asmx",
        "username" => "EXAMPLE\\alice",
        "password" => "secret",
        "mailbox" => "alice@example.com",
        "verify_ssl" => "true"
      }

      assert ExchangeCreation.create_with_validation(user.id, params, lapsed_auth(user)) ==
               {:error, :reauthentication_required}

      assert Management.list_calendar_integrations(user.id) == []
    end
  end

  describe "reconnecting a calendar with credentials" do
    setup %{user: user} do
      integration =
        insert(:calendar_integration,
          user: user,
          provider: "caldav",
          base_url: "https://caldav.example.com",
          username_encrypted: Encryption.encrypt("alice"),
          password_encrypted: Encryption.encrypt("oldpass"),
          calendar_paths: ["/calendars/alice/default/"],
          calendar_list: [
            %{
              "id" => "/calendars/alice/default/",
              "path" => "/calendars/alice/default/",
              "name" => "Default",
              "type" => "calendar",
              "selected" => true
            }
          ],
          is_active: false
        )

      %{integration: integration}
    end

    @new_credentials %{
      "url" => "https://caldav.example.com",
      "username" => "alice",
      "password" => "newpass"
    }

    defp stored(integration) do
      CalendarIntegrationSchema
      |> Repo.get!(integration.id)
      |> CalendarIntegrationSchema.decrypt_credentials()
    end

    test "reconnect_for_user/4 is refused", %{user: user, integration: integration} do
      assert Reconnection.reconnect_for_user(
               user.id,
               integration.id,
               @new_credentials,
               lapsed_auth(user)
             ) == {:error, :reauthentication_required}

      assert stored(integration).password == "oldpass"
    end

    test "finalise_for_user/4 writes nothing", %{user: user, integration: integration} do
      payload = %{
        credentials: %{url: "https://caldav.other.example.com", username: "bob", password: "x"},
        calendars: [%{"id" => "/b/", "path" => "/b/", "name" => "B", "type" => "calendar"}]
      }

      assert Reconnection.finalise_for_user(
               user.id,
               integration.id,
               %{payload: payload, selected_paths: ["/b/"]},
               lapsed_auth(user)
             ) == {:error, :reauthentication_required}

      stored = stored(integration)
      assert stored.base_url == "https://caldav.example.com"
      assert stored.username == "alice"
      assert stored.calendar_paths == ["/calendars/alice/default/"]
    end

    test "reconnect_and_resume_for_user/4 leaves the integration paused",
         %{user: user, integration: integration} do
      discover = fn _provider, url, username, password ->
        {:ok,
         %{
           calendars: [
             %{
               "id" => "/calendars/alice/default/",
               "path" => "/calendars/alice/default/",
               "name" => "Default",
               "type" => "calendar"
             }
           ],
           discovery_credentials: %{url: url, username: username, password: password}
         }}
      end

      assert Reconnection.reconnect_and_resume_for_user(
               user.id,
               integration.id,
               @new_credentials,
               [discover: discover] ++ lapsed_auth(user)
             ) == {:error, :reauthentication_required}

      stored = stored(integration)
      refute stored.is_active
      assert stored.password == "oldpass"
    end
  end

  describe "video" do
    test "an edit that moves a custom link is refused; a rename is not", %{user: user} do
      {:ok, integration} =
        Video.create_integration(
          user.id,
          :custom,
          %{name: "Room", custom_meeting_url: "https://video.example.com/a"},
          recent_auth(user)
        )

      auth = lapsed_auth(user)

      assert Video.update_integration(
               user.id,
               integration.id,
               %{custom_meeting_url: "https://video.example.com/b"},
               auth
             ) == {:error, :reauthentication_required}

      assert Repo.get!(VideoIntegrationSchema, integration.id).custom_meeting_url ==
               "https://video.example.com/a"

      assert {:ok, %{name: "Renamed", custom_meeting_url: "https://video.example.com/a"}} =
               Video.update_integration(user.id, integration.id, %{name: "Renamed"}, auth)
    end

    # Unreadable credentials compare with nothing, so replacing or removing
    # them must still count as a change of where meetings are held.
    test "repairing a Jitsi server whose credentials cannot be read is refused", %{user: user} do
      integration =
        insert(:video_integration,
          user: user,
          provider: "jitsi",
          base_url: "https://meet.example.com",
          api_key_encrypted: nil,
          client_id_encrypted: :crypto.strong_rand_bytes(40),
          client_secret_encrypted: :crypto.strong_rand_bytes(40),
          needs_reauth: true
        )

      auth = lapsed_auth(user)

      for attrs <- [
            %{client_id: "app", client_secret: String.duplicate("n", 40)},
            %{remove_token_authentication: true}
          ] do
        assert Video.update_integration(user.id, integration.id, attrs, auth) ==
                 {:error, :reauthentication_required}
      end

      stored = Repo.get!(VideoIntegrationSchema, integration.id)
      assert stored.client_secret_encrypted == integration.client_secret_encrypted
      assert stored.needs_reauth
    end

    # As with calendar OAuth, no helper expectation is set.
    test "oauth_authorization_url/3 starts no flow", %{user: user} do
      for opts <- [lapsed_auth(user), []] do
        assert Video.oauth_authorization_url(user.id, :zoom, opts) ==
                 {:error, :reauthentication_required}
      end

      assert pending_flows(user) == []
    end
  end
end
