defmodule Tymeslot.EmailSending.ConnectionsTest do
  @moduledoc "Verifies owner-scoped SMTP reservations release on return and holder death."

  use ExUnit.Case, async: true

  @moduletag :emails
  @moduletag :security

  alias Tymeslot.EmailSending.Connections

  test "all ten owner slots must be full before another connection is refused" do
    owner_id = System.unique_integer([:positive])
    assert Connections.limit() == 10
    holders = for _slot <- 1..Connections.limit(), do: hold(owner_id)

    assert {:error, :no_free_slot} =
             Connections.with_owner(owner_id, fn -> send(self(), :unexpected_work) end)

    refute_received :unexpected_work

    assert {:ok, :other_owner} =
             Connections.with_owner(owner_id + 1, fn -> {:ok, :other_owner} end)

    {holder, monitor} = hd(holders)
    send(holder, :release)
    assert_receive {:DOWN, ^monitor, :process, ^holder, :normal}
    assert {:ok, :released} = Connections.with_owner(owner_id, fn -> {:ok, :released} end)
  end

  test "Microsoft serves one mailbox four requests at a time, so a fifth send is refused" do
    owner_id = System.unique_integer([:positive])
    for _slot <- 1..4, do: hold(owner_id, :microsoft)

    assert {:error, :no_free_slot} =
             Connections.with_owner(
               owner_id,
               fn -> send(self(), :unexpected_work) end,
               :microsoft
             )

    refute_received :unexpected_work
  end

  test "Google limits how fast one account sends, so a third send at a time is refused" do
    owner_id = System.unique_integer([:positive])
    for _slot <- 1..2, do: hold(owner_id, :google)

    assert {:error, :no_free_slot} =
             Connections.with_owner(
               owner_id,
               fn -> send(self(), :unexpected_work) end,
               :google
             )

    refute_received :unexpected_work
  end

  test "a dead holder cannot keep an owner permanently blocked" do
    owner_id = System.unique_integer([:positive])
    holders = for _slot <- 1..Connections.limit(), do: hold(owner_id)
    {holder, monitor} = hd(holders)
    Process.exit(holder, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^holder, :killed}

    assert {:ok, :recovered} = Connections.with_owner(owner_id, fn -> {:ok, :recovered} end)
  end

  test "callback exceptions propagate and still release the reservation" do
    owner_id = System.unique_integer([:positive])
    for _slot <- 1..(Connections.limit() - 1), do: hold(owner_id)

    assert_raise RuntimeError, "delivery bookkeeping failed", fn ->
      Connections.with_owner(owner_id, fn -> raise "delivery bookkeeping failed" end)
    end

    assert {:ok, :released} = Connections.with_owner(owner_id, fn -> {:ok, :released} end)
  end

  test "exits and throws from the callback propagate, including another server's call exit" do
    owner_id = System.unique_integer([:positive])

    assert catch_exit(Connections.with_owner(owner_id, fn -> exit(:send_failed) end)) ==
             :send_failed

    assert catch_throw(Connections.with_owner(owner_id, fn -> throw(:send_thrown) end)) ==
             :send_thrown

    assert {:noproc, {GenServer, :call, [:"no such server", :status, _timeout]}} =
             catch_exit(
               Connections.with_owner(owner_id, fn ->
                 GenServer.call(:"no such server", :status)
               end)
             )

    assert {:ok, :released} = Connections.with_owner(owner_id, fn -> {:ok, :released} end)
  end

  test "a callback returning a lock-shaped error runs only once" do
    owner_id = System.unique_integer([:positive])

    assert {:error, :refresh_in_progress} =
             Connections.with_owner(owner_id, fn ->
               send(self(), :ran)
               {:error, :refresh_in_progress}
             end)

    assert_received :ran
    refute_received :ran
  end

  test "invalid owners cannot run unreserved work" do
    for owner <- [nil, 0, -1, "123"] do
      assert {:error, :invalid_owner} =
               Connections.with_owner(owner, fn -> send(self(), :unexpected_work) end)
    end

    refute_received :unexpected_work
  end

  defp hold(owner_id, method \\ :smtp) do
    parent = self()

    wait = fn ->
      send(parent, {:reserved, self()})

      receive do
        :release -> :ok
      end
    end

    {holder, monitor} =
      spawn_monitor(fn -> Connections.with_owner(owner_id, wait, method) end)

    on_exit(fn -> if Process.alive?(holder), do: Process.exit(holder, :kill) end)
    assert_receive {:reserved, ^holder}
    {holder, monitor}
  end
end
