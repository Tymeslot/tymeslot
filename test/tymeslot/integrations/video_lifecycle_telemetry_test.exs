defmodule Tymeslot.Integrations.VideoLifecycleTelemetryTest do
  @moduledoc """
  A video provider being connected, tested and removed is reported by
  provider.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :integrations
  @moduletag :video

  import Mox
  import Tymeslot.Factory

  alias Tymeslot.Integrations.Video
  alias Tymeslot.Test.TelemetryCapture

  setup :verify_on_exit!

  describe "lifecycle telemetry" do
    setup do
      ref =
        TelemetryCapture.attach([
          [:tymeslot, :video, :connected],
          [:tymeslot, :integration, :disconnected],
          [:tymeslot, :integration, :test_connection]
        ])

      %{user: insert(:user), ref: ref}
    end

    test "a connected provider is reported with its stored provider name",
         %{user: user, ref: ref} do
      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 200}}
      end)

      attrs = %{
        "name" => "My MiroTalk",
        "base_url" => "https://mirotalk.test",
        "api_key" => "test-key"
      }

      assert {:ok, _integration} =
               Video.create_integration(user.id, :mirotalk, attrs, recent_auth(user.id))

      assert_received {[:tymeslot, :video, :connected], ^ref, %{count: 1},
                       %{provider: "mirotalk"}}

      refute_received {[:tymeslot, :integration, :test_connection], ^ref, _, _}
    end

    test "a connection test is reported with its type, provider and result",
         %{user: user, ref: ref} do
      integration =
        insert(:video_integration, user: user, provider: "mirotalk", api_key: "key123")

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 200, body: "{}"}}
      end)

      assert {:ok, _message} = Video.test_connection(user.id, integration.id)

      assert_received {[:tymeslot, :integration, :test_connection], ^ref, %{duration: _},
                       %{type: "video", provider: "mirotalk", success: true}}

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 403, body: ~s({"error":"Unauthorized!"})}}
      end)

      assert {:error, _reason} = Video.test_connection(user.id, integration.id)

      assert_received {[:tymeslot, :integration, :test_connection], ^ref, %{duration: _},
                       %{type: "video", provider: "mirotalk", success: false}}
    end

    test "a refused connection is not a connected provider",
         %{user: user, ref: ref} do
      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 403, body: ~s({"error":"Unauthorized!"})}}
      end)

      attrs = %{
        "name" => "Bad MiroTalk",
        "base_url" => "https://mirotalk.test",
        "api_key" => "bad-key"
      }

      assert {:error, _reason} =
               Video.create_integration(user.id, :mirotalk, attrs, recent_auth(user.id))

      refute_received {[:tymeslot, :video, :connected], ^ref, _, _}
    end

    test "a removed integration is reported as disconnected, by provider",
         %{user: user, ref: ref} do
      integration = insert(:video_integration, user: user, provider: "mirotalk")

      assert {:ok, :deleted} = Video.delete_integration(user.id, integration.id)

      assert_received {[:tymeslot, :integration, :disconnected], ^ref, %{count: 1},
                       %{kind: :video, provider: :mirotalk}}
    end

    test "removing an integration together with its rooms is reported once",
         %{user: user, ref: ref} do
      integration = insert(:video_integration, user: user, provider: "mirotalk")

      assert {:ok, :cleanup_scheduled} =
               Video.delete_integration(user.id, integration.id, delete_rooms: true)

      assert_received {[:tymeslot, :integration, :disconnected], ^ref, %{count: 1},
                       %{kind: :video, provider: :mirotalk}}

      refute_received {[:tymeslot, :integration, :disconnected], ^ref, _, _}
    end

    test "nothing is reported when the integration belongs to someone else",
         %{user: user, ref: ref} do
      integration = insert(:video_integration, user: insert(:user), provider: "mirotalk")

      assert {:error, _reason} = Video.delete_integration(user.id, integration.id)

      refute_received {[:tymeslot, :integration, :disconnected], ^ref, _, _}
    end

    test "a provider revoking an account reports every integration it removes",
         %{user: user, ref: ref} do
      insert(:video_integration, user: user, provider: "zoom", provider_account_id: "acct-1")

      insert(:video_integration,
        user: insert(:user),
        provider: "zoom",
        provider_account_id: "acct-1"
      )

      insert(:video_integration, user: user, provider: "zoom", provider_account_id: "acct-2")

      assert {:ok, 2} = Video.disconnect_by_provider_account("zoom", "acct-1")

      assert_received {[:tymeslot, :integration, :disconnected], ^ref, %{count: 1},
                       %{kind: :video, provider: :zoom}}

      assert_received {[:tymeslot, :integration, :disconnected], ^ref, %{count: 1},
                       %{kind: :video, provider: :zoom}}

      refute_received {[:tymeslot, :integration, :disconnected], ^ref, _, _}
    end
  end
end
