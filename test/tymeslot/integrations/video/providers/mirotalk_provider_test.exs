defmodule Tymeslot.Integrations.Video.Providers.MiroTalkProviderTest do
  use ExUnit.Case, async: true
  @moduletag :integrations

  import Mox
  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]

  alias Tymeslot.Integrations.Video.Providers.MiroTalk.JoinUrlBuilder
  alias Tymeslot.Integrations.Video.Providers.MiroTalkProvider
  alias Tymeslot.Test.LogCapture

  setup :verify_on_exit!

  describe "config_schema/0" do
    test "returns schema with required fields" do
      schema = MiroTalkProvider.config_schema()

      assert schema[:api_key][:type] == :string
      assert schema[:api_key][:required] == true
      assert schema[:base_url][:type] == :string
      assert schema[:base_url][:required] == true
    end
  end

  describe "validate_config/1" do
    test "returns error when api_key is missing" do
      config = %{base_url: "https://mirotalk.example.com"}

      assert {:error, message} = MiroTalkProvider.validate_config(config)
      assert String.contains?(message, "api_key")
    end

    test "returns error when base_url is missing" do
      config = %{api_key: "test_api_key"}

      assert {:error, message} = MiroTalkProvider.validate_config(config)
      assert String.contains?(message, "base_url")
    end

    # `validate_config/1` is the cheap structural gate; `test_connection/1` is
    # the one function that talks to the customer's server. Callers such as
    # `ProviderRegistry.test_provider_connection/2` run both in sequence, so a
    # network call here would double every scheduled health probe.
    test "accepts a complete config without touching the network" do
      config = %{api_key: "test_key", base_url: "https://mirotalk.example.com"}

      expect(Tymeslot.HTTPClientMock, :post, 0, fn _url, _body, _headers, _http_opts ->
        {:ok, %Req.Response{status: 200}}
      end)

      assert :ok = MiroTalkProvider.validate_config(config)
    end

    test "rejects a base_url pointing at a private address without touching the network" do
      config = %{api_key: "test_key", base_url: "http://127.0.0.1:3000"}

      expect(Tymeslot.HTTPClientMock, :post, 0, fn _url, _body, _headers, _http_opts ->
        {:ok, %Req.Response{status: 200}}
      end)

      assert {:error, _message} = MiroTalkProvider.validate_config(config)
    end

    test "rejects a base_url that is not an HTTP(S) URL" do
      config = %{api_key: "test_key", base_url: "not a url"}

      assert {:error, _message} = MiroTalkProvider.validate_config(config)
    end
  end

  describe "test_connection/1" do
    # One attempt, not two: the cleartext retry carries the API key, so it is
    # gated on the operator having opted into private addresses for video.
    test "returns error when connection fails, without retrying in the clear" do
      with_scoped_config(:tymeslot, :allow_private_ips_for_calendar, false)
      with_scoped_config(:tymeslot, :allow_private_ips_for_video, nil)
      config = %{api_key: "test_key", base_url: "http://mirotalk.example.com"}

      expect(Tymeslot.HTTPClientMock, :post, 1, fn _url, _body, _headers, _http_opts ->
        {:error, %Req.TransportError{reason: :econnrefused}}
      end)

      assert {:error, {:unreachable, message}} = MiroTalkProvider.perform_connection_test(config)
      assert String.contains?(message, "Connection refused")
    end

    test "retries on the base URL's scheme when private addresses are allowed for video" do
      with_scoped_config(:tymeslot, :allow_private_ips_for_video, true)
      config = %{api_key: "test_key", base_url: "http://mirotalk.example.com"}

      expect(Tymeslot.HTTPClientMock, :post, 2, fn _url, _body, _headers, _http_opts ->
        {:error, %Req.TransportError{reason: :econnrefused}}
      end)

      assert {:error, {:unreachable, message}} = MiroTalkProvider.perform_connection_test(config)
      assert String.contains?(message, "Connection refused")
    end

    test "says what kept the server from being reached" do
      config = %{api_key: "test_key", base_url: "https://mirotalk.example.com"}

      for {reason, expected} <- [
            nxdomain: "Domain not found",
            econnrefused: "Connection refused",
            timeout: "Connection timeout",
            ehostunreach: "Connection failed: "
          ] do
        expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _http_opts ->
          {:error, %Req.TransportError{reason: reason}}
        end)

        assert {:error, {:unreachable, message}} =
                 MiroTalkProvider.perform_connection_test(config)

        assert String.starts_with?(message, expected), "#{reason} was worded #{inspect(message)}"
      end
    end

    # The tag, not the message, is what the web layer classifies on, so it has
    # to distinguish a rejected credential from a server the URL can't reach.
    test "tags a 401 as :invalid_api_key" do
      config = %{api_key: "bad_key", base_url: "https://mirotalk.example.com"}

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _http_opts ->
        {:ok, %Req.Response{status: 401, body: "Unauthorized"}}
      end)

      assert {:error, {:invalid_api_key, message}} =
               MiroTalkProvider.perform_connection_test(config)

      # An "Unauthorized" body takes the explicit branch, which names the key
      # rather than falling back to the generic authentication message.
      assert message == "Invalid API key - Authentication failed"
    end

    test "tags MiroTalk's own refusal of the key, a 403, as :invalid_api_key" do
      for scope <- [:interactive, :background] do
        config = %{
          api_key: "bad_key",
          base_url: "https://mirotalk.example.com",
          connection_test_scope: scope
        }

        expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _http_opts ->
          {:ok, %Req.Response{status: 403, body: ~s({"error":"Unauthorized!"})}}
        end)

        assert {:error, {:invalid_api_key, "Invalid API key - Authentication failed"}} =
                 MiroTalkProvider.perform_connection_test(config)
      end
    end

    test "tags any other 403 as :unreachable" do
      config = %{api_key: "test_key", base_url: "https://mirotalk.example.com"}

      bodies = [
        # The endpoint is switched off in MiroTalk's own configuration.
        ~s({"error":"This endpoint has been disabled. Please contact the administrator for further information."}),
        # The caller's address is not on MiroTalk's allow list.
        ~s({"error":"Forbidden","message":"Access denied from this IP address."}),
        # A proxy in front of the server.
        "<html><body><h1>403 Unauthorized</h1></body></html>",
        ""
      ]

      for body <- bodies do
        expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _http_opts ->
          {:ok, %Req.Response{status: 403, body: body}}
        end)

        assert {:error, {:unreachable, message}} =
                 MiroTalkProvider.perform_connection_test(config)

        assert message =~ "Access forbidden"
      end
    end

    test "tags a 404 as :unreachable" do
      config = %{api_key: "test_key", base_url: "https://mirotalk.example.com"}

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _http_opts ->
        {:ok, %Req.Response{status: 404}}
      end)

      assert {:error, {:unreachable, _message}} = MiroTalkProvider.perform_connection_test(config)
    end

    test "keeps the status of a 404, but not of a 403, for a background health probe" do
      config = %{
        api_key: "test_key",
        base_url: "https://mirotalk.example.com",
        connection_test_scope: :background
      }

      for {status, tag} <- [{404, :http_error}, {403, :unreachable}] do
        expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _http_opts ->
          {:ok, %Req.Response{status: status}}
        end)

        assert {:error, reason} = MiroTalkProvider.perform_connection_test(config)
        assert elem(reason, 0) == tag
      end
    end

    test "tags a rejected base URL as :unreachable without touching the network" do
      config = %{api_key: "test_key", base_url: "not a url"}

      expect(Tymeslot.HTTPClientMock, :post, 0, fn _url, _body, _headers, _http_opts ->
        {:ok, %Req.Response{status: 200}}
      end)

      assert {:error, {:unreachable, _message}} = MiroTalkProvider.perform_connection_test(config)
    end

    test "redacts and truncates error bodies in logs" do
      config = %{api_key: "test_key", base_url: "https://mirotalk.example.com"}

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _http_opts ->
        {:ok,
         %Req.Response{
           status: 500,
           body:
             "{\"secret_error\": \"token=ya29.secret\", \"long\": \"#{String.duplicate("a", 3000)}\"}"
         }}
      end)

      LogCapture.attach(scope: :test)

      MiroTalkProvider.perform_connection_test(config)

      # The body goes to metadata, which the console formatter drops, so this
      # must be asserted against the captured record rather than `capture_log`.
      refute LogCapture.dump(LogCapture.await_log("Provider API error")) =~ "ya29.secret"
    end
  end

  describe "the address requests go to" do
    test "is the saved one, port included, for every call that carries the API key" do
      config = %{api_key: "test_key", base_url: "https://mirotalk.example.com:8443"}
      test_pid = self()

      expect(Tymeslot.HTTPClientMock, :post, 3, fn url, _body, headers, _http_opts ->
        send(test_pid, {:requested, url, List.keyfind(headers, "authorization", 0)})

        body = %{
          "meeting" => "https://mirotalk.example.com:8443/join/room123",
          "join" => "https://mirotalk.example.com:8443/join?room=room123"
        }

        {:ok, %Req.Response{status: 200, body: Jason.encode!(body)}}
      end)

      assert {:ok, _message} = MiroTalkProvider.perform_connection_test(config)
      assert {:ok, _room} = MiroTalkProvider.create_meeting_room(config)

      assert {:ok, _join_url} =
               MiroTalkProvider.create_join_url(
                 %{room_id: "room123", provider_config: config},
                 "Ada",
                 "ada@example.com",
                 "attendee",
                 nil
               )

      key = {"authorization", "test_key"}
      assert_received {:requested, "https://mirotalk.example.com:8443/api/v1/meeting", ^key}
      assert_received {:requested, "https://mirotalk.example.com:8443/api/v1/meeting", ^key}
      assert_received {:requested, "https://mirotalk.example.com:8443/api/v1/join", ^key}
    end

    # Port 443 may be another service's, which the API key is not for.
    test "is the named port over HTTPS alone where private addresses are not allowed" do
      with_scoped_config(:tymeslot, :allow_private_ips_for_calendar, false)
      with_scoped_config(:tymeslot, :allow_private_ips_for_video, nil)
      config = %{api_key: "test_key", base_url: "http://mirotalk.example.com:3000"}
      test_pid = self()

      expect(Tymeslot.HTTPClientMock, :post, 1, fn url, _body, _headers, _http_opts ->
        send(test_pid, {:requested, url})
        {:error, %Req.TransportError{reason: :closed}}
      end)

      assert {:error, {:unreachable, _message}} = MiroTalkProvider.perform_connection_test(config)
      assert_received {:requested, "https://mirotalk.example.com:3000/api/v1/meeting"}
    end

    test "is only ever the named port, over HTTPS first, for a plain http address" do
      with_scoped_config(:tymeslot, :allow_private_ips_for_video, true)
      config = %{api_key: "test_key", base_url: "http://mirotalk.internal:3000"}
      test_pid = self()

      expect(Tymeslot.HTTPClientMock, :post, 2, fn url, _body, _headers, _http_opts ->
        send(test_pid, {:requested, url})

        case url do
          "https://" <> _rest -> {:error, %Req.TransportError{reason: :closed}}
          "http://" <> _rest -> {:ok, %Req.Response{status: 200, body: "{}"}}
        end
      end)

      assert {:ok, _message} = MiroTalkProvider.perform_connection_test(config)

      assert_received {:requested, "https://mirotalk.internal:3000/api/v1/meeting"}
      assert_received {:requested, "http://mirotalk.internal:3000/api/v1/meeting"}
    end
  end

  describe "extract_room_id/1" do
    test "extracts room ID from full MiroTalk URL" do
      meeting_url = "https://mirotalk.example.com/join/abc-def-123"

      assert MiroTalkProvider.extract_room_id(meeting_url) == "abc-def-123"
    end

    test "extracts room ID from URL with multiple path segments" do
      meeting_url = "https://mirotalk.example.com/meeting/room/xyz-789"

      assert MiroTalkProvider.extract_room_id(meeting_url) == "xyz-789"
    end

    test "returns the URL itself if no path segments" do
      meeting_url = "https://mirotalk.example.com"

      assert MiroTalkProvider.extract_room_id(meeting_url) == meeting_url
    end

    test "handles nil input" do
      assert MiroTalkProvider.extract_room_id(nil) == nil
    end

    test "handles empty string" do
      assert MiroTalkProvider.extract_room_id("") == nil
    end
  end

  describe "sanitize_input/1" do
    test "removes special characters" do
      assert JoinUrlBuilder.sanitize_input("John<script>alert(1)</script>") ==
               "Johnscriptalert1script"
    end

    test "allows letters, numbers, spaces, dots, dashes, underscores, apostrophes, and @ symbols" do
      assert JoinUrlBuilder.sanitize_input("John O'Brien-Smith_123 @test.com") ==
               "John O'Brien-Smith_123 @test.com"
    end

    test "truncates to 64 characters" do
      long_name = String.duplicate("a", 100)
      result = JoinUrlBuilder.sanitize_input(long_name)

      assert String.length(result) == 64
    end

    test "preserves unicode letters" do
      assert JoinUrlBuilder.sanitize_input("José García") == "José García"
    end

    test "handles nil by returning empty string" do
      assert JoinUrlBuilder.sanitize_input(nil) == ""
    end

    test "handles non-string input by returning empty string" do
      assert JoinUrlBuilder.sanitize_input(123) == ""
    end
  end

  describe "create_meeting_room/1" do
    test "successfully creates a meeting room" do
      config = %{api_key: "test_key", base_url: "https://mirotalk.example.com"}

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _http_opts ->
        {:ok,
         %Req.Response{
           status: 200,
           body: Jason.encode!(%{"meeting" => "https://mirotalk.example.com/join/room123"})
         }}
      end)

      assert {:ok, room_data} = MiroTalkProvider.create_meeting_room(config)
      assert room_data.room_id == "https://mirotalk.example.com/join/room123"
      assert room_data.meeting_url == "https://mirotalk.example.com/join/room123"
    end

    test "returns error when API response is malformed JSON" do
      config = %{api_key: "test_key", base_url: "https://mirotalk.example.com"}

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _http_opts ->
        {:ok, %Req.Response{status: 200, body: "not valid json{{"}}
      end)

      assert {:error, :malformed_response} = MiroTalkProvider.create_meeting_room(config)
    end

    test "returns error when a 200 response carries no room identifier" do
      config = %{api_key: "test_key", base_url: "https://mirotalk.example.com"}

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _http_opts ->
        {:ok, %Req.Response{status: 200, body: Jason.encode!(%{"unexpected" => "data"})}}
      end)

      assert {:error, :invalid_room_response} = MiroTalkProvider.create_meeting_room(config)
    end

    test "returns error when the room identifier is an empty string" do
      config = %{api_key: "test_key", base_url: "https://mirotalk.example.com"}

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _http_opts ->
        {:ok, %Req.Response{status: 200, body: Jason.encode!(%{"meeting" => ""})}}
      end)

      assert {:error, :invalid_room_response} = MiroTalkProvider.create_meeting_room(config)
    end

    test "returns error when the JSON body is not an object" do
      config = %{api_key: "test_key", base_url: "https://mirotalk.example.com"}

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _http_opts ->
        {:ok, %Req.Response{status: 200, body: Jason.encode!(["room123"])}}
      end)

      assert {:error, :invalid_room_response} = MiroTalkProvider.create_meeting_room(config)
    end

    test "handles API errors gracefully" do
      config = %{api_key: "test_key", base_url: "https://mirotalk.example.com"}

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _http_opts ->
        {:ok, %Req.Response{status: 403, body: ~s({"error":"Unauthorized!"})}}
      end)

      assert {:error, {:http_error, 403, _body}} = MiroTalkProvider.create_meeting_room(config)
    end
  end

  describe "create_join_url/5" do
    test "successfully creates a join URL via API" do
      room_data = %{
        room_id: "room123",
        provider_config: %{base_url: "https://mirotalk.example.com", api_key: "test_key"}
      }

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _http_opts ->
        {:ok,
         %Req.Response{
           status: 200,
           body: Jason.encode!(%{"join" => "https://mirotalk.example.com/join/room123?token=abc"})
         }}
      end)

      assert {:ok, join_url} =
               MiroTalkProvider.create_join_url(
                 room_data,
                 "John Doe",
                 "john@example.com",
                 "attendee",
                 DateTime.utc_now()
               )

      assert join_url == "https://mirotalk.example.com/join/room123?token=abc"
    end

    # A link signed here would be refused by the server, which signs tokens with
    # a key of its own; on an error the caller hands out the room's address.
    test "returns the error if the API fails" do
      room_data = %{
        room_id: "room123",
        provider_config: %{base_url: "https://mirotalk.example.com", api_key: "test_key"}
      }

      # Mock API failure
      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _http_opts ->
        {:ok, %Req.Response{status: 500, body: "Error"}}
      end)

      assert {:error, {:http_error, 500, _message}} =
               MiroTalkProvider.create_join_url(
                 room_data,
                 "John Doe",
                 "john@example.com",
                 "attendee",
                 DateTime.utc_now()
               )
    end
  end
end
