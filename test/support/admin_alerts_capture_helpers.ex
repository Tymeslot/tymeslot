defmodule Tymeslot.AdminAlertsCaptureHelpers do
  @moduledoc """
  Test helpers for capturing admin alerts.

  Both setups install a notifier that sends every alert to the calling test,
  whichever process raised it. They differ in whose alerts they capture:

    * `capture_scoped_admin_alerts/1` captures those raised by the test and the
      processes working for it (`Tymeslot.ProcessScope`), so the module may be
      `async: true`. Use it unless the alert comes from outside that tree.
    * `capture_admin_alerts/1` captures those of the whole node, for an alert
      raised by a process the test did not start (a named GenServer such as a
      circuit breaker, or a supervised monitor). The module must be
      `async: false`.

  A test changing `:admin_alerts_impl` after the scoped setup does it with
  `with_scoped_config/3`: the scoped value hides a node-wide one.

  ## Usage

      import Tymeslot.AdminAlertsCaptureHelpers

      setup :capture_scoped_admin_alerts

      test "raises an alert" do
        # trigger code under test
        assert_receive {:send_alert, :some_event, %{} = payload}
      end
  """

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.AppEnv

  defmodule TestNotifier do
    @moduledoc false
    @behaviour Tymeslot.Infrastructure.AdminAlerts

    @impl Tymeslot.Infrastructure.AdminAlerts
    def send_alert(event_type, payload) do
      pid = AppEnv.get_env(:tymeslot, :admin_alerts_test_pid)
      send(pid, {:send_alert, event_type, payload})
      :ok
    end
  end

  @doc """
  Setup callback capturing the admin alerts the calling test's own processes
  raise.
  """
  @spec capture_scoped_admin_alerts(map()) :: :ok
  def capture_scoped_admin_alerts(_context \\ %{}) do
    with_scoped_config(:tymeslot, notifier_config())
  end

  @doc """
  Setup callback capturing every admin alert raised on the node, for a module
  that is `async: false`. The config is restored on test exit.
  """
  @spec capture_admin_alerts(map()) :: :ok
  def capture_admin_alerts(_context \\ %{}) do
    setup_config(:tymeslot, notifier_config())
  end

  defp notifier_config, do: [admin_alerts_impl: TestNotifier, admin_alerts_test_pid: self()]
end
