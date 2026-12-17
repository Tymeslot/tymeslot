defmodule Tymeslot.Test.FailingAdminAlertNotifier do
  @moduledoc """
  An admin alert delivery that raises, which `Tymeslot.Infrastructure.AdminAlerts`
  answers with `{:error, exception}`. It sends `{:attempted, type}` to the
  process raising the alert first, so a test that raises it in its own
  process can tell the alert was tried.

  Install it for one test with
  `with_scoped_config(:tymeslot, :admin_alerts_impl, Tymeslot.Test.FailingAdminAlertNotifier)`.
  """

  @behaviour Tymeslot.Infrastructure.AdminAlerts

  @impl Tymeslot.Infrastructure.AdminAlerts
  def send_alert(type, _payload) do
    send(self(), {:attempted, type})
    raise "the mail relay is unreachable"
  end
end
