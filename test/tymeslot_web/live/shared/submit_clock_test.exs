defmodule TymeslotWeb.Live.Shared.SubmitClockTest do
  # A rejoin cannot be driven through `Phoenix.LiveViewTest`, which joins with
  # `_mounts` 0 every time, so the hook is exercised on a socket built as
  # LiveView builds one during mount.
  use ExUnit.Case, async: true

  @moduletag :security
  @moduletag :unit

  alias Phoenix.LiveView.Socket
  alias TymeslotWeb.Live.Shared.SubmitClock

  defp mounted(connect_params, transport_pid \\ self()) do
    socket = %Socket{
      transport_pid: transport_pid,
      private: %{connect_params: connect_params},
      assigns: %{__changed__: %{}}
    }

    {:cont, socket} = SubmitClock.on_mount(:default, %{}, %{}, socket)
    socket
  end

  test "a first join times the form" do
    socket = %{"_mounts" => 0} |> mounted() |> SubmitClock.start()
    assert is_integer(SubmitClock.shown_at(socket))
  end

  test "a rejoin after a dropped connection leaves the form untimed" do
    socket = %{"_mounts" => 1} |> mounted() |> SubmitClock.start()
    assert SubmitClock.shown_at(socket) == nil
  end

  test "the static render takes no reading" do
    socket = %{} |> mounted(nil) |> SubmitClock.start()
    assert SubmitClock.shown_at(socket) == nil
  end
end
