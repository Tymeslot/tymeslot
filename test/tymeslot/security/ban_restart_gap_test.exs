defmodule Tymeslot.Security.BanRestartGapTest do
  # Stops the application's ban process, whose tables every test shares.
  use TymeslotWeb.ConnCase, async: false

  @moduletag :security
  @moduletag sync: :global_state

  alias Tymeslot.Security.Ban

  @ip "203.0.113.9"

  setup do
    :ok = Supervisor.terminate_child(Tymeslot.Supervisor, Ban)
    on_exit(fn -> {:ok, _pid} = Supervisor.restart_child(Tymeslot.Supervisor, Ban) end)
  end

  test "while the ban process restarts, nothing is banned or recorded" do
    assert Ban.check(@ip) == :ok
    assert Ban.signal(@ip, :scanner_probe) == :ok
    assert Ban.ban(@ip, :timer.minutes(10), "manual") == :ok
    assert Ban.lift(@ip) == :ok
  end

  test "requests are served while the ban process restarts" do
    assert request("/wp-login.php").status == 404
    assert request("/").status != 429
  end

  defp request(path) do
    build_conn()
    |> put_req_header("x-forwarded-for", @ip)
    |> get(path)
  end
end
