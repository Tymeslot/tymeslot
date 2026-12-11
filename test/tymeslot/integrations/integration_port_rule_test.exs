defmodule Tymeslot.Integrations.IntegrationPortRuleTest do
  @moduledoc """
  An integration address naming a port web servers do not listen on is
  refused where it is entered, before anything connects to it
  (`Tymeslot.Security.SsrfGuard.validate_port/2`). One saved on such a port
  keeps working: it can be renamed, reconnected at the same address, and
  synced. The request-time half lives in `Ics.FeedSsrfTest`.

  Every test runs as `:prod`, the only environment the rule applies in.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :integrations
  @moduletag :security

  import Mox
  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Creation
  alias Tymeslot.Integrations.Calendar.Management
  alias Tymeslot.Integrations.Calendar.Reconnection
  alias Tymeslot.Integrations.Video
  alias Tymeslot.Integrations.Video.VideoIntegrationSchema
  alias Tymeslot.Security.Encryption

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot, :environment, :prod)
    with_scoped_config(:tymeslot, :allow_private_ips_for_calendar, false)
    with_scoped_config(:tymeslot, :allow_private_ips_for_video, false)
    %{user: insert(:user)}
  end

  describe "a calendar feed subscription" do
    # No HTTP stub: Mox fails the test if the probe fetches anything.
    test "on port 25 is refused at save, naming the allowed ports, and nothing is saved",
         %{user: user} do
      params = %{"name" => "Team feed", "url" => "https://feeds.example.com:25/team.ics"}

      assert {:error, {:form_errors, %{url: message}}} =
               Creation.create_subscription_with_validation(user.id, params, recent_auth(user))

      assert message =~ "80, 443, 2079-2080, 5000-5001, 5232, 8000-8999"
      assert Repo.all(from(i in CalendarIntegrationSchema, where: i.user_id == ^user.id)) == []
    end
  end

  describe "a CalDAV integration saved on port 25" do
    setup %{user: user} do
      %{
        integration:
          insert(:calendar_integration, user: user, base_url: "https://dav.example.com:25/")
      }
    end

    test "can still be renamed", %{integration: integration} do
      assert {:ok, %{name: "Renamed"}} =
               Management.update_calendar_integration(integration, %{name: "Renamed"})
    end

    test "cannot be moved to another refused port", %{integration: integration} do
      assert {:error, changeset} =
               Management.update_calendar_integration(integration, %{
                 base_url: "https://dav.example.com:6379/"
               })

      assert {message, _opts} = changeset.errors[:base_url]
      assert message =~ "5232"
    end

    test "is reconnected at its stored address without the port rule", %{integration: integration} do
      discover = fn _provider, url, _username, _password ->
        send(self(), {:discovered, url})
        {:error, {:auth, "refused"}}
      end

      params = %{"url" => integration.base_url, "username" => "me", "password" => "secret"}

      assert {:error, :invalid_credentials} =
               Reconnection.reconnect(integration, params, discover: discover)

      assert_received {:discovered, "https://dav.example.com:25/"}
    end

    # The stored address keeps its trailing slash; the one written back is
    # normalised, and discovery may also hand back another path on the server.
    test "is reconnected through to the saved credentials at its own address", %{
      integration: integration
    } do
      discover = fn _provider, _url, _username, _password ->
        {:ok,
         %{
           calendars: [
             %{"id" => "/dav/me/home/", "path" => "/dav/me/home/", "name" => "Home"}
           ],
           discovery_credentials: %{
             url: "https://DAV.example.com:25/dav/",
             username: "me",
             password: "new-secret"
           }
         }}
      end

      params = %{"url" => integration.base_url, "username" => "me", "password" => "new-secret"}

      assert {:ok, :needs_calendar_selection, payload} =
               Reconnection.reconnect(integration, params, discover: discover)

      assert {:ok, updated} =
               Reconnection.finalise_account_change(integration, payload, ["/dav/me/home/"])

      assert %{port: 25} = URI.parse(Repo.get!(CalendarIntegrationSchema, updated.id).base_url)
    end

    test "is not moved to another host on the same refused port", %{integration: integration} do
      assert {:error, changeset} =
               Management.update_calendar_integration(integration, %{
                 base_url: "https://other.example.com:25/"
               })

      assert {message, _opts} = changeset.errors[:base_url]
      assert message =~ "5232"
    end

    test "is not reconnected at a new address on a refused port", %{integration: integration} do
      discover = fn _provider, url, _username, _password ->
        send(self(), {:discovered, url})
        {:error, {:auth, "refused"}}
      end

      params = %{
        "url" => "https://other.example.com:25/",
        "username" => "me",
        "password" => "secret"
      }

      assert {:error, message} = Reconnection.reconnect(integration, params, discover: discover)
      assert message =~ "5232"
      refute_received {:discovered, _url}
    end
  end

  describe "a Jitsi server" do
    test "on port 6379 is refused at save, and nothing is saved", %{user: user} do
      assert {:error, %Ecto.Changeset{} = changeset} =
               Video.create_integration(
                 user.id,
                 :jitsi,
                 %{name: "Our Jitsi", base_url: "https://meet.example.com:6379"},
                 recent_auth(user.id)
               )

      assert {message, _opts} = changeset.errors[:base_url]
      assert message =~ "8000-8999"
      assert Repo.all(from(i in VideoIntegrationSchema, where: i.user_id == ^user.id)) == []
    end
  end

  describe "a custom meeting link saved on port 9443" do
    setup %{user: user} do
      integration =
        insert(:video_integration,
          user: user,
          provider: "custom",
          base_url: nil,
          custom_meeting_url: "https://meet.example.com:9443/room-a"
        )

      %{integration: integration}
    end

    test "can be pointed at another room on the same server", %{
      user: user,
      integration: integration
    } do
      assert {:ok, %{custom_meeting_url: "https://meet.example.com:9443/room-b"}} =
               Video.update_integration(
                 user.id,
                 integration.id,
                 %{custom_meeting_url: "https://meet.example.com:9443/room-b"},
                 recent_auth(user.id)
               )
    end

    test "is not moved to another host on the same refused port", %{
      user: user,
      integration: integration
    } do
      assert {:error, message} =
               Video.update_integration(
                 user.id,
                 integration.id,
                 %{custom_meeting_url: "https://other.example.com:9443/room-a"},
                 recent_auth(user.id)
               )

      assert message =~ "8000-8999"
    end
  end

  describe "a MiroTalk integration" do
    setup %{user: user} do
      integration =
        insert(:video_integration,
          user: user,
          provider: "mirotalk",
          base_url: "https://mirotalk.example.com:25",
          api_key_encrypted: Encryption.encrypt("test-key")
        )

      %{integration: integration}
    end

    test "saved on port 25 can still be renamed", %{user: user, integration: integration} do
      assert {:ok, %{name: "Renamed"}} =
               Video.update_integration(
                 user.id,
                 integration.id,
                 %{name: "Renamed", base_url: integration.base_url},
                 recent_auth(user.id)
               )
    end

    # No HTTP stub: Mox fails the test if the probe reaches the new address.
    test "is not moved to a new address on a refused port", %{
      user: user,
      integration: integration
    } do
      assert {:error, message} =
               Video.update_integration(
                 user.id,
                 integration.id,
                 %{base_url: "https://other.example.com:6379"},
                 recent_auth(user.id)
               )

      assert message =~ "8000-8999"

      assert %VideoIntegrationSchema{base_url: "https://mirotalk.example.com:25"} =
               Repo.get!(VideoIntegrationSchema, integration.id)
    end
  end
end
