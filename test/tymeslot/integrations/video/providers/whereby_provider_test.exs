defmodule Tymeslot.Integrations.Video.Providers.WherebyProviderTest do
  # Mox expectations live in the shared HTTP mock; keep the same shape the
  # other provider tests use. verify_on_exit! keeps this module's own
  # expectations its own, so it runs concurrently.
  use ExUnit.Case, async: true
  @moduletag :integrations

  import Mox

  alias Tymeslot.Integrations.Video.Providers.WherebyProvider
  alias Tymeslot.Integrations.Video.RoomData

  setup :verify_on_exit!

  @api_base "https://api.whereby.dev/v1"

  defp meeting_response(overrides \\ %{}) do
    Map.merge(
      %{
        "meetingId" => "9cf691bf-f2d5-4420-bda9-ee8607bb558b",
        "startDate" => "2026-12-02T10:00:00.000Z",
        "endDate" => "2027-01-01T10:00:00.000Z",
        "roomUrl" => "https://example.whereby.com/room-abc123",
        "hostRoomUrl" => "https://example.whereby.com/room-abc123?roomKey=eFhcG..i00ZG"
      },
      overrides
    )
  end

  describe "identity" do
    test "declares its connection-test bucket" do
      assert WherebyProvider.connection_test_bucket() == :whereby
    end

    test "exposes the fixed API host" do
      assert WherebyProvider.api_host() == @api_base
    end
  end

  describe "config_schema/0" do
    test "requires an API key and nothing else" do
      schema = WherebyProvider.config_schema()

      assert schema[:api_key][:required] == true
      assert schema[:api_key][:type] == :string
      assert Map.keys(schema) == [:api_key]
    end
  end

  describe "validate_config/1" do
    test "accepts a config with an API key" do
      assert :ok = WherebyProvider.validate_config(%{api_key: "key-123456"})
    end

    test "refuses a config whose API key is missing" do
      assert {:error, message} = WherebyProvider.validate_config(%{})
      assert message =~ "api_key"
    end
  end

  describe "credential_spec/0" do
    test "stores the key encrypted and names no URL field" do
      spec = WherebyProvider.credential_spec()

      assert spec[:credential_pairs] == [{:api_key, :api_key_encrypted}]
      assert spec[:url_fields] == []
      assert spec[:required] == []
    end
  end

  describe "perform_connection_test/1" do
    test "sends one authenticated read and accepts a 200" do
      expect(Tymeslot.HTTPClientMock, :get, fn url, headers, _opts ->
        assert url == @api_base <> "/meetings?limit=1"
        assert {"Authorization", "Bearer secret-key"} in headers
        {:ok, %Req.Response{status: 200, body: %{"results" => [], "cursor" => nil}}}
      end)

      assert {:ok, message} =
               WherebyProvider.perform_connection_test(%{api_key: "secret-key"})

      assert message =~ "Connection successful"
    end

    test "tags a 401 as :invalid_api_key" do
      expect(Tymeslot.HTTPClientMock, :get, fn _url, _headers, _opts ->
        {:ok, %Req.Response{status: 401, body: "{\"error\": \"Unauthorized\"}"}}
      end)

      assert {:error, {:invalid_api_key, message}} =
               WherebyProvider.perform_connection_test(%{api_key: "bad-key-99"})

      assert message =~ "API key"
    end

    test "tags a 429 as :throttled" do
      expect(Tymeslot.HTTPClientMock, :get, fn _url, _headers, _opts ->
        {:ok, %Req.Response{status: 429, body: ""}}
      end)

      assert {:error, {:throttled, message}} =
               WherebyProvider.perform_connection_test(%{api_key: "secret-key"})

      assert message =~ "Rate limited by Whereby"
    end

    test "tags a 5xx as :unreachable" do
      expect(Tymeslot.HTTPClientMock, :get, fn _url, _headers, _opts ->
        {:ok, %Req.Response{status: 503, body: ""}}
      end)

      assert {:error, {:unreachable, _message}} =
               WherebyProvider.perform_connection_test(%{api_key: "secret-key"})
    end

    for {reason, text} <- [
          econnrefused: "connection refused",
          nxdomain: "Domain not found",
          timeout: "Connection timed out"
        ] do
      test "reports #{reason} as :unreachable without a second attempt" do
        expect(Tymeslot.HTTPClientMock, :get, 1, fn _url, _headers, _opts ->
          {:error, %Req.TransportError{reason: unquote(reason)}}
        end)

        assert {:error, {:unreachable, message}} =
                 WherebyProvider.perform_connection_test(%{api_key: "secret-key"})

        assert message =~ unquote(text)
      end
    end

    test "refuses an unusable config without touching the network" do
      expect(Tymeslot.HTTPClientMock, :get, 0, fn _url, _headers, _opts ->
        {:ok, %Req.Response{status: 200, body: %{"results" => [], "cursor" => nil}}}
      end)

      assert {:error, {:unreachable, _message}} = WherebyProvider.perform_connection_test(%{})
    end
  end

  describe "create_meeting_room/1" do
    setup do
      %{config: %{api_key: "secret-key", event_details: %{end_time: ~U[2026-12-02 11:00:00Z]}}}
    end

    test "POSTs one unguessable group room that outlives any reschedule and answers it",
         %{config: config} do
      expect(Tymeslot.HTTPClientMock, :post, fn url, body, headers, _opts ->
        assert url == @api_base <> "/meetings"
        assert {"Authorization", "Bearer secret-key"} in headers

        payload = Jason.decode!(body)
        assert payload["roomMode"] == "group"
        assert payload["roomNamePattern"] == "uuid"
        assert payload["fields"] == ["hostRoomUrl"]

        # Ten years from now, whatever the booking's own end.
        {:ok, end_date, 0} = DateTime.from_iso8601(payload["endDate"])
        assert_in_delta DateTime.diff(end_date, DateTime.utc_now()), 3650 * 86_400, 60

        {:ok, %Req.Response{status: 201, body: meeting_response()}}
      end)

      assert {:ok, %RoomData{} = room} = WherebyProvider.create_meeting_room(config)
      assert room.room_id == "9cf691bf-f2d5-4420-bda9-ee8607bb558b"
      assert room.meeting_url == "https://example.whereby.com/room-abc123"
      assert room.provider_data[:host_room_url] =~ "roomKey="
      assert room.provider_config == config
    end

    test "reports a refused key as :unauthorized", %{config: config} do
      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 401, body: "{\"error\": \"Unauthorized\"}"}}
      end)

      assert {:error, :unauthorized} = WherebyProvider.create_meeting_room(config)
    end

    test "reports a throttled request as :rate_limited", %{config: config} do
      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 429, body: ""}}
      end)

      assert {:error, :rate_limited} = WherebyProvider.create_meeting_room(config)
    end

    for field <- ["roomUrl", "meetingId"] do
      test "refuses a 201 with no #{field} as :invalid_room_response", %{config: config} do
        expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
          {:ok, %Req.Response{status: 201, body: meeting_response(%{unquote(field) => nil})}}
        end)

        assert {:error, :invalid_room_response} = WherebyProvider.create_meeting_room(config)
      end
    end

    test "refuses a config whose key is missing without touching the network", %{config: config} do
      expect(Tymeslot.HTTPClientMock, :post, 0, fn _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 201, body: meeting_response()}}
      end)

      assert {:error, _message} =
               WherebyProvider.create_meeting_room(Map.delete(config, :api_key))
    end
  end

  describe "create_join_url/5" do
    test "hands the organiser the host room URL when the API returned one" do
      room = %RoomData{
        room_id: "room-abc123",
        meeting_url: "https://example.whereby.com/room-abc123",
        provider_data: %{
          host_room_url: "https://example.whereby.com/room-abc123?roomKey=eFhcG..i00ZG"
        },
        provider_config: %{api_key: "secret-key"}
      }

      assert {:ok, url} =
               WherebyProvider.create_join_url(room, "Ada", "ada@example.com", "organizer", nil)

      assert url =~ "roomKey="
      assert url != room.meeting_url
    end

    test "falls back to the plain room URL when the API returned no host URL" do
      room = %RoomData{
        room_id: "room-abc123",
        meeting_url: "https://example.whereby.com/room-abc123",
        provider_data: %{host_room_url: nil},
        provider_config: %{api_key: "secret-key"}
      }

      assert {:ok, url} =
               WherebyProvider.create_join_url(room, "Ada", "ada@example.com", "organizer", nil)

      assert url == room.meeting_url
    end

    test "hands every other participant the plain room URL" do
      room = %RoomData{
        room_id: "room-abc123",
        meeting_url: "https://example.whereby.com/room-abc123",
        provider_data: %{host_room_url: "https://example.whereby.com/room-abc123?roomKey=secret"},
        provider_config: %{api_key: "secret-key"}
      }

      assert {:ok, url} =
               WherebyProvider.create_join_url(room, "Lo", "lo@example.com", "participant", nil)

      assert url == room.meeting_url
      refute url =~ "roomKey="
    end
  end

  describe "extract_room_id/1" do
    test "reads the room name out of a Whereby URL" do
      assert WherebyProvider.extract_room_id("https://example.whereby.com/room-abc123") ==
               "room-abc123"
    end

    test "reads nil out of a host-only URL and of nothing at all" do
      assert WherebyProvider.extract_room_id("https://whereby.com") == nil
      assert WherebyProvider.extract_room_id(nil) == nil
      assert WherebyProvider.extract_room_id("") == nil
    end
  end

  describe "delete_meeting_room/2" do
    test "DELETEs the room by id" do
      expect(Tymeslot.HTTPClientMock, :delete, fn url, headers, _opts ->
        assert url == @api_base <> "/meetings/room-abc123"
        assert {"Authorization", "Bearer secret-key"} in headers
        {:ok, %Req.Response{status: 204, body: ""}}
      end)

      assert :ok =
               WherebyProvider.delete_meeting_room("room-abc123", %{api_key: "secret-key"})
    end

    test "counts a room the provider no longer has as deleted" do
      expect(Tymeslot.HTTPClientMock, :delete, fn _url, _headers, _opts ->
        {:ok, %Req.Response{status: 404, body: ""}}
      end)

      assert :ok = WherebyProvider.delete_meeting_room("room-abc123", %{api_key: "secret-key"})
    end

    test "refuses locally when the stored key no longer decrypts" do
      expect(Tymeslot.HTTPClientMock, :delete, 0, fn _url, _headers, _opts ->
        {:ok, %Req.Response{status: 204, body: ""}}
      end)

      assert {:error, :unauthorized} =
               WherebyProvider.delete_meeting_room("room-abc123", %{api_key: nil})
    end

    test "refuses locally when the stored key is blank" do
      expect(Tymeslot.HTTPClientMock, :delete, 0, fn _url, _headers, _opts ->
        {:ok, %Req.Response{status: 204, body: ""}}
      end)

      assert {:error, :unauthorized} =
               WherebyProvider.delete_meeting_room("room-abc123", %{api_key: ""})
    end

    test "reports a refused key rather than leaving the room silently" do
      expect(Tymeslot.HTTPClientMock, :delete, fn _url, _headers, _opts ->
        {:ok, %Req.Response{status: 401, body: ""}}
      end)

      assert {:error, :unauthorized} =
               WherebyProvider.delete_meeting_room("room-abc123", %{api_key: "bad-key-99"})
    end
  end
end
