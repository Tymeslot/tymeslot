defmodule TymeslotWeb.LiveSocketLogTest do
  # Not async: lowering the primary Logger level is global.
  use ExUnit.Case, async: false

  @moduletag :infrastructure
  @moduletag sync: :logger

  alias Phoenix.Socket.V2.JSONSerializer
  alias Tymeslot.Test.LogCapture
  alias TymeslotWeb.Endpoint
  alias TymeslotWeb.LiveSocket

  test "a connect logs its parameters for a developer and nothing in production" do
    assert connect_lines(:info) == []
    assert [%{level: :debug}] = connect_lines(:debug)
  end

  defp connect_lines(logger_level) do
    LogCapture.with_capture([logger_level: logger_level, scope: :test], fn ->
      assert {:ok, _state} =
               LiveSocket.connect(%{
                 endpoint: Endpoint,
                 transport: :websocket,
                 options: [serializer: [{JSONSerializer, "~> 2.0.0"}]],
                 params: %{"vsn" => "2.0.0", "timezone" => "Europe/Lisbon"},
                 connect_info: %{}
               })
    end)

    Enum.filter(LogCapture.drain(), &(LogCapture.message_text(&1.msg) =~ "CONNECTED TO"))
  end
end
