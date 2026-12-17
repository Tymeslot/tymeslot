defmodule Tymeslot.AbuseReportTestHelpers do
  @moduledoc """
  Turns abuse reports on for one test. `Tymeslot.AbuseReports.enabled?/0`
  also needs admin alerts on with a valid recipient, so all three keys are
  set, scoped to the test's processes (`ConfigTestHelpers.with_scoped_config/2`).
  """

  import Tymeslot.ConfigTestHelpers

  @doc "Turns abuse reports on for the calling test; usable as a `setup` callback."
  @spec enable_abuse_reports(map()) :: :ok
  def enable_abuse_reports(_context \\ %{}) do
    with_scoped_config(:tymeslot,
      abuse_reports_enabled: true,
      admin_alerts_enabled: true,
      admin_alert_email: "operator@example.com"
    )
  end
end
