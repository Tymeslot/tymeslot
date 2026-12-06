defmodule TymeslotWeb.Live.Shared.SubmitClockTest do
  # A rejoin cannot be driven through `Phoenix.LiveViewTest`, which joins with
  # `_mounts` 0 every time, so the hook is exercised on a socket built as
  # LiveView builds one during mount.
  use ExUnit.Case, async: true

  @moduletag :security
  @moduletag :unit

  import Tymeslot.Test.ClockHelpers

  alias Phoenix.LiveView.Socket
  alias Tymeslot.Clock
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

  # A form shown again usually comes back filled in, so a quick press of the
  # button must not count as an instant submit.
  test "showing the form again keeps the first reading" do
    freeze_clock(~U[2026-12-06 10:00:00Z])
    socket = %{"_mounts" => 0} |> mounted() |> SubmitClock.start()
    first = SubmitClock.shown_at(socket)

    freeze_clock(DateTime.add(Clock.utc_now(), 30, :second))
    socket = SubmitClock.start(socket)

    assert SubmitClock.shown_at(socket) == first
    assert SubmitClock.check(socket, :booking) == :ok
  end
end
