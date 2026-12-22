defmodule Tymeslot.Integrations.Calendar.Google.OAuthRejectionLogTest do
  @moduledoc """
  A callback refused for its missing calendar scope is logged by whoever
  handles the callback, so the helper that finds it stays silent.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :calendar
  @moduletag :integrations
  @moduletag sync: :logger

  import Mox
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Integrations.Calendar.Google.OAuthHelper
  alias Tymeslot.Test.LogCapture

  setup :verify_on_exit!

  test "the helper returns the refusal without a line of its own" do
    with_scoped_config(:tymeslot, :google_oauth, client_id: "test-id", client_secret: "secret")

    expect(Tymeslot.HTTPClientMock, :request, fn :post, _url, _body, _headers, _opts ->
      body = %{"access_token" => "at", "refresh_token" => "rt", "scope" => "openid email"}
      {:ok, %{status: 200, body: Jason.encode!(Map.put(body, "expires_in", 3600))}}
    end)

    LogCapture.attach(logger_level: :info, scope: :test)

    assert {:error, :calendar_scope_missing} =
             OAuthHelper.handle_callback("code", "http://uri", %{
               user_id: insert(:user).id,
               integration_id: nil
             })

    refused = for %{msg: msg} <- LogCapture.drain(), do: LogCapture.message_text(msg)
    assert Enum.filter(refused, &(&1 =~ ~r/reject|scope/i)) == []
  end
end
