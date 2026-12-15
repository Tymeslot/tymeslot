defmodule TymeslotWeb.LiveSocketTest do
  use ExUnit.Case, async: true

  @moduletag :security

  import Tymeslot.ConfigTestHelpers

  alias Phoenix.Socket.V2.JSONSerializer
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Test.LogCapture
  alias TymeslotWeb.Endpoint
  alias TymeslotWeb.LiveSocket

  @budget 1_500
  @connects 600
  @heartbeat Jason.encode!([nil, "1", "phoenix", "heartbeat", %{}])

  describe "handle_in/2" do
    test "closes a connection that sends past its budget" do
      state = connect()

      assert refused_frames(state, @budget) == 0
      assert {:stop, {:shutdown, :event_flood}, ^state} = send_frame(state)
    end

    test "gives every connection its own budget" do
      state = connect()
      refused_frames(state, @budget)
      assert {:stop, _reason, _state} = send_frame(state)

      other = Task.async(fn -> send_frame(connect()) end)
      assert {:reply, :ok, _frame, _state} = Task.await(other)
    end

    test "does not count upload chunks" do
      state = connect()
      # Nobody joined the topic, so each is answered with an error.
      chunk = binary_push("lvu:0", "chunk")

      for _chunk <- 0..@budget do
        assert {:reply, :error, _frame, _state} =
                 LiveSocket.handle_in({chunk, opcode: :binary}, state)
      end

      assert {:reply, :ok, _frame, _state} = send_frame(state)
    end

    test "counts every binary frame that is not an upload chunk" do
      state = connect()
      heartbeat = binary_push("phoenix", "heartbeat")

      for _frame <- 1..@budget do
        assert {:reply, :ok, _frame, _state} =
                 LiveSocket.handle_in({heartbeat, opcode: :binary}, state)
      end

      # A join starts a process, and a chunk is one only on an upload's topic.
      for {topic, event} <- [
            {"phoenix", "heartbeat"},
            {"lv:page", "phx_join"},
            {"lv:page", "chunk"}
          ] do
        assert {:stop, {:shutdown, :event_flood}, ^state} =
                 LiveSocket.handle_in({binary_push(topic, event), opcode: :binary}, state)
      end
    end

    # Logged addresses are truncated to their network.
    test "logs the flood as a security event naming the visitor, not the proxy" do
      LogCapture.attach(scope: :test)

      state =
        connect(%{
          peer_data: %{address: {127, 0, 0, 1}, port: 0, ssl_cert: nil},
          x_headers: [{"x-forwarded-for", "203.0.113.9"}],
          user_agent: "flooder/1.0"
        })

      refused_frames(state, @budget)
      refute_received {:captured_log, %{meta: %{event_type: "liveview_event_flood"}}}

      send_frame(state)

      assert_received {:captured_log,
                       %{level: :warning, meta: %{event_type: "liveview_event_flood"} = meta}}

      assert %{ip_address: "203.0.113.0/24", user_agent: "flooder/1.0"} = meta
      refute_received {:captured_log, _second_line}
    end

    test "names a directly connected peer, whatever address its headers claim" do
      LogCapture.attach(scope: :test)
      with_scoped_config(:tymeslot, :trusted_proxies, [])

      state =
        connect(%{
          peer_data: %{address: {198, 51, 100, 7}, port: 0, ssl_cert: nil},
          x_headers: [{"x-forwarded-for", "203.0.113.9"}]
        })

      refused_frames(state, @budget)
      send_frame(state)

      assert_received {:captured_log, %{meta: %{event_type: "liveview_event_flood"} = meta}}
      assert meta.ip_address == "198.51.100.0/24"
    end
  end

  describe "connect/3" do
    test "refuses an address that connects past its budget, and no other" do
      visitor = behind_proxy("203.0.113.9")

      assert refused_connects(visitor, @connects) == 0
      assert try_connect(visitor) == :error
      assert {:ok, _state} = try_connect(behind_proxy("198.51.100.7"))
    end

    test "a refused connect spends nothing, so a retry gets in once there is room" do
      visitor = behind_proxy("203.0.113.9")
      refused_connects(visitor, @connects)

      assert refused_connects(visitor, 50) == 50
      RateLimiter.release(:live_socket_connects, "203.0.113.9", 1)

      assert {:ok, _state} = try_connect(visitor)
      assert try_connect(visitor) == :error
    end

    test "logs an address's refusals once, as a security event" do
      LogCapture.attach(scope: :test)
      visitor = Map.put(behind_proxy("203.0.113.9"), :user_agent, "flooder/1.0")

      refused_connects(visitor, @connects)
      refute_received {:captured_log, %{meta: %{event_type: "liveview_connect_flood"}}}

      assert refused_connects(visitor, 5) == 5

      assert_received {:captured_log,
                       %{level: :warning, meta: %{event_type: "liveview_connect_flood"} = meta}}

      assert %{ip_address: "203.0.113.0/24", user_agent: "flooder/1.0"} = meta
      refute_received {:captured_log, %{meta: %{event_type: "liveview_connect_flood"}}}
    end
  end

  test "serves both LiveView sockets" do
    sockets = for {path, module, _opts} <- Endpoint.__sockets__(), do: {path, module}

    assert {"/live", LiveSocket} in sockets
    assert {"/embed-live", LiveSocket} in sockets
  end

  defp connect(connect_info \\ %{}) do
    {:ok, state} = try_connect(connect_info)
    {:ok, state} = LiveSocket.init(state)
    state
  end

  defp try_connect(connect_info) do
    LiveSocket.connect(%{
      endpoint: Endpoint,
      transport: :websocket,
      options: [serializer: [{JSONSerializer, "~> 2.0.0"}]],
      params: %{"vsn" => "2.0.0"},
      connect_info: connect_info
    })
  end

  defp refused_connects(connect_info, count),
    do: Enum.count(1..count, fn _connect -> try_connect(connect_info) == :error end)

  defp behind_proxy(ip) do
    %{
      peer_data: %{address: {127, 0, 0, 1}, port: 0, ssl_cert: nil},
      x_headers: [{"x-forwarded-for", ip}]
    }
  end

  # A client's push in the serializer's binary form, which upload chunks use.
  defp binary_push(topic, event) do
    <<0, 1, 1, byte_size(topic), byte_size(event), "1", "2", topic::binary, event::binary,
      "bytes">>
  end

  defp send_frame(state), do: LiveSocket.handle_in({@heartbeat, opcode: :text}, state)

  defp refused_frames(state, count),
    do: Enum.count(1..count, fn _frame -> not match?({:reply, :ok, _, _}, send_frame(state)) end)
end
