defmodule Tymeslot.Integrations.Video.ConnectionTestLogTest do
  @moduledoc """
  What a video connection test logs. The background health check runs one for
  every integration, so a passing test is no news, and a failing one is a
  single line that says which integration failed.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :integrations
  @moduletag sync: :logger

  import Mox
  import Tymeslot.Factory

  alias Tymeslot.GoogleOAuthHelperMock
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Video.Connection
  alias Tymeslot.Integrations.Video.Providers.ProviderAdapter
  alias Tymeslot.Test.LogCapture

  @failed "Connection test failed"
  @meet_scope "https://www.googleapis.com/auth/meetings.space.created"

  setup :verify_on_exit!

  setup do
    LogCapture.attach(logger_level: :debug, scope: :test)
    :ok
  end

  defp google_meet, do: insert(:video_integration, user: insert(:user), provider: "google_meet")

  defp mirotalk do
    insert(:video_integration, user: insert(:user), provider: "mirotalk", api_key: "key123")
  end

  # Each line at `:info` or above whose message matches `pattern`.
  defp visible_lines(pattern) do
    for %{level: level, msg: msg, meta: meta} <- LogCapture.drain(),
        level != :debug,
        message = LogCapture.message_text(msg),
        message =~ pattern,
        do: {level, message, meta}
  end

  # A Google Meet test has Google refresh the token and reads the scopes it names.
  defp expect_refresh(scope) do
    expect(GoogleOAuthHelperMock, :refresh_access_token, fn _token, _scope, _opts ->
      {:ok,
       %{
         access_token: "new-access",
         refresh_token: "new-refresh",
         expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
         scope: scope
       }}
    end)
  end

  test "a passing test logs nothing at info" do
    integration = google_meet()
    expect_refresh(@meet_scope)

    assert {:ok, _message} = Connection.test_integration(integration, scope: :background)
    assert visible_lines(~r//) == []
  end

  describe "a failing test" do
    test "of Google Meet is reported once, with its integration" do
      %{id: id} = integration = google_meet()
      expect_refresh("openid")

      assert {:error, _message} = Connection.test_integration(integration, scope: :background)

      assert [{:error, @failed, %{provider: :google_meet, integration_id: ^id, reason: reason}}] =
               visible_lines(~r/connection test/i)

      assert reason =~ "insufficient_scope"
    end

    test "of a provider whose calls need no integration names it too" do
      %{id: id} = integration = mirotalk()

      stub(HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:error, %Req.TransportError{reason: :timeout}}
      end)

      assert {:error, _reason} = Connection.test_integration(integration, scope: :background)

      assert [{:error, @failed, %{provider: :mirotalk, integration_id: ^id}}] =
               visible_lines(~r/connection test/i)
    end

    test "from the setup form has no integration to name" do
      stub(HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:error, %Req.TransportError{reason: :timeout}}
      end)

      assert {:error, _reason} =
               ProviderAdapter.test_connection(:mirotalk, %{
                 api_key: "key",
                 base_url: "https://setup-log.example.com"
               })

      assert [{:error, @failed, meta}] = visible_lines(~r/connection test/i)
      refute Map.has_key?(meta, :integration_id)
    end
  end

  test "a refused token refresh names the integration" do
    %{id: id} = integration = google_meet()

    expect(GoogleOAuthHelperMock, :refresh_access_token, fn _token, _scope, _opts ->
      {:error, "Token refresh failed: invalid_grant"}
    end)

    assert {:error, _message} = Connection.test_integration(integration, scope: :background)

    assert [{:error, _text, %{integration_id: ^id}}] =
             visible_lines(~r/Failed to refresh video OAuth token/)
  end
end
