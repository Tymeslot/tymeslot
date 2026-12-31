defmodule Tymeslot.Integrations.Calendar.ConnectionTest do
  use Tymeslot.DataCase, async: true
  @moduletag :integrations

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Mox
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Connection
  alias Tymeslot.Security.Encryption

  setup :verify_on_exit!

  describe "test_connection/1" do
    for {provider, path, message} <- [
          {"caldav", "/calendars/alice/", "CalDAV connection successful"},
          {"nextcloud", "/remote.php/dav/calendars/alice/", "Nextcloud connection successful"}
        ] do
      test "asks a #{provider} server for the account's calendars, signed in as its owner" do
        test_pid = self()

        stub(Tymeslot.HTTPClientMock, :request, fn :propfind, url, _body, headers, _opts ->
          send(test_pid, {:probed, URI.parse(url).path, Map.new(headers)["Authorization"]})
          {:ok, %Req.Response{status: 207, body: ""}}
        end)

        integration = server_integration(insert(:user), unquote(provider), [])

        assert Connection.test_connection(integration) == {:ok, unquote(message)}
        assert_received {:probed, unquote(path), "Basic " <> credentials}
        assert Base.decode64!(credentials) == "alice:secret"
      end
    end

    # The owner learns it was the address, in their language: the reason
    # comes back from discovery as :private_address, not as a sentence.
    test "names a private server address in the owner's language" do
      user = insert(:user)

      integration = %{
        user_id: user.id,
        provider: "caldav",
        base_url: "https://10.0.0.5",
        username: "user",
        password: "pass",
        calendar_paths: []
      }

      assert {:error, message} =
               Gettext.with_locale(TymeslotWeb.Gettext, "de", fn ->
                 Connection.test_connection(integration)
               end)

      assert message == "Private oder lokale Netzwerkadressen sind nicht zulässig"
    end

    test "tests Google Calendar provider connection" do
      user = insert(:user)

      integration = %{
        provider: "google",
        access_token: "test_token",
        refresh_token: "refresh_token",
        user_id: user.id
      }

      # Mock connection test
      expect(GoogleCalendarAPIMock, :list_primary_events, fn _int, _start, _end ->
        {:ok, []}
      end)

      result = Connection.test_connection(integration)

      assert {:ok, "Google Calendar connection successful"} = result
    end

    test "gives an interactive caller copy for refused credentials" do
      user = insert(:user)

      stub(Tymeslot.HTTPClientMock, :request, fn :propfind, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 401, body: ""}}
      end)

      assert {:error, message} = Connection.test_connection(apple_integration(user))
      assert message =~ "app-specific password"
    end

    test "gives a background probe the reason the health check classifies" do
      user = insert(:user)

      stub(Tymeslot.HTTPClientMock, :request, fn :propfind, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 401, body: ""}}
      end)

      # Prose reaches `ErrorAnalysis.classify_error/1` as an unfamiliar string
      # and is recorded as transient, so a scheduled probe must be handed the
      # reason itself.
      assert {:error, :unauthorized} =
               Connection.test_connection(apple_integration(user), scope: :background)
    end

    test "a background probe of a CalDAV server that does not answer asks once" do
      user = insert(:user)
      count_requests(fn -> {:error, %Req.TransportError{reason: :timeout}} end)

      for paths <- [["/calendars/alice/work/"], []], provider <- ~w(caldav nextcloud radicale) do
        integration = server_integration(user, provider, paths)

        assert {:error, _reason} = Connection.test_connection(integration, scope: :background)
        assert requests() == 1, "#{provider} with #{length(paths)} calendars"
      end
    end

    # A timed-out answer to the guessed path ends the test there; a wrong
    # path goes on to the RFC 4791 chain, whose requests are sent once too.
    test "a background probe walks the discovery chain without retrying it" do
      user = insert(:user)
      test_pid = self()

      stub(Tymeslot.HTTPClientMock, :request, fn :propfind, url, _body, _headers, _opts ->
        send(test_pid, {:requested, url})

        if URI.parse(url).path in [nil, "", "/"] or url =~ "well-known",
          do: {:error, %Req.TransportError{reason: :timeout}},
          else: {:ok, %Req.Response{status: 404, body: ""}}
      end)

      integration = server_integration(user, "caldav", [])
      assert {:error, _reason} = Connection.test_connection(integration, scope: :background)

      urls = requested_urls()
      assert length(urls) > 1
      assert urls == Enum.uniq(urls)
    end

    test "a test somebody waits for still retries a CalDAV server" do
      user = insert(:user)
      count_requests(fn -> {:error, %Req.TransportError{reason: :timeout}} end)

      assert {:error, _message} =
               Connection.test_connection(server_integration(user, "caldav", ["/work/"]))

      assert requests() > 1
    end

    # The body is no calendar, so only a test that reads it can refuse it.
    test "a background probe of a subscribed feed does not read it, a test somebody waits for does" do
      with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
      ReqTest.stub(:tymeslot_http, &Conn.send_resp(&1, 200, "not a calendar"))

      integration =
        CalendarIntegrationSchema.decrypt_credentials(
          insert(:calendar_integration,
            provider: "ics_url",
            base_url: "https://feeds.example.com",
            username_encrypted: nil,
            password_encrypted: nil,
            subscription_url_encrypted: Encryption.encrypt("https://feeds.example.com/basic.ics")
          )
        )

      assert {:ok, _message} = Connection.test_connection(integration, scope: :background)
      assert {:error, _message} = Connection.test_connection(integration)
    end

    # Each provider's own test answers a timeout in its own form (a raw
    # reason or a worded sentence); the owner reads the same advice either way.
    test "gives every provider on a server its owner runs the unreachable-server advice on a timeout" do
      user = insert(:user)

      stub(Tymeslot.HTTPClientMock, :request, fn _method, _url, _body, _headers, _opts ->
        {:error, %Req.TransportError{reason: :timeout}}
      end)

      for provider <- ~w(caldav nextcloud radicale zimbra baikal) do
        assert {:error, message} =
                 Connection.test_connection(%{
                   provider: provider,
                   base_url: "https://cal.example.com",
                   username: "alice",
                   password: "secret",
                   calendar_paths: [],
                   user_id: user.id
                 })

        assert message =~ "only reachable from your organisation's network or over a VPN",
               "#{provider}: #{message}"
      end
    end

    test "keeps the generic timeout wording for a provider with a fixed address" do
      user = insert(:user)

      stub(Tymeslot.HTTPClientMock, :request, fn _method, _url, _body, _headers, _opts ->
        {:error, %Req.TransportError{reason: :timeout}}
      end)

      assert {:error, "The request timed out. Please try again."} =
               Connection.test_connection(apple_integration(user))
    end

    test "returns error for provider with invalid atom" do
      integration = %{
        provider: "nonexistent_provider"
      }

      result = Connection.test_connection(integration)

      assert {:error, :unsupported_provider} = result
    end

    test "returns error for unknown provider type" do
      integration = %{
        provider: "unknown"
      }

      result = Connection.test_connection(integration)

      assert {:error, :unsupported_provider} = result
    end
  end

  defp apple_integration(user) do
    %{
      provider: "apple",
      base_url: "https://caldav.icloud.com",
      username: "alice",
      password: "wrong",
      calendar_paths: [],
      user_id: user.id
    }
  end

  defp server_integration(user, provider, calendar_paths) do
    %{
      provider: provider,
      base_url: "https://cal.example.com",
      username: "alice",
      password: "secret",
      calendar_paths: calendar_paths,
      user_id: user.id
    }
  end

  defp count_requests(answer) do
    test_pid = self()

    stub(Tymeslot.HTTPClientMock, :request, fn _method, url, _body, _headers, _opts ->
      send(test_pid, {:requested, url})
      answer.()
    end)
  end

  defp requests, do: length(requested_urls())

  defp requested_urls do
    receive do
      {:requested, url} -> [url | requested_urls()]
    after
      0 -> []
    end
  end
end
