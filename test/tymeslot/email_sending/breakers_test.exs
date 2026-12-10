defmodule Tymeslot.EmailSending.BreakersTest do
  @moduledoc "Verifies which failures each account breaker absorbs and which propagate."

  use ExUnit.Case, async: true

  @moduletag :emails

  alias Tymeslot.EmailSending.{Breakers, Sender}

  setup do
    id = System.unique_integer([:positive])

    sender = %Sender{
      kind: :custom_sender,
      owner_id: id,
      settings_id: id,
      revision: 1,
      from_name: "Bookings",
      from_address: "bookings@example.com"
    }

    %{sender: sender}
  end

  test "a send's exception comes back as an error result", %{sender: sender} do
    assert {:error, %RuntimeError{message: "send failed"}} =
             Breakers.call(sender, fn -> raise "send failed" end, [])
  end

  test "exits and throws from a send propagate and leave the breaker usable", %{sender: sender} do
    assert catch_exit(Breakers.call(sender, fn -> exit(:send_failed) end, [])) == :send_failed
    assert catch_throw(Breakers.call(sender, fn -> throw(:send_thrown) end, [])) == :send_thrown
    assert {:ok, :sent} = Breakers.call(sender, fn -> {:ok, :sent} end, [])
  end

  test "a breaker that dies on the permission request refuses without running the send", %{
    sender: sender
  } do
    {:via, Registry, {registry, key}} = Breakers.name(sender)
    parent = self()

    # Stands in for a breaker that stops while the request is in flight.
    {dying, monitor} =
      spawn_monitor(fn ->
        {:ok, _owner} = Registry.register(registry, key, nil)
        send(parent, :registered)

        receive do
          {:"$gen_call", _from, :request_permission} -> exit(:breaker_expired)
        end
      end)

    assert_receive :registered

    assert {:error, :breaker_unavailable} =
             Breakers.call(sender, fn -> send(parent, :unexpected_send) end, [])

    assert_receive {:DOWN, ^monitor, :process, ^dying, :breaker_expired}
    refute_received :unexpected_send
  end
end
