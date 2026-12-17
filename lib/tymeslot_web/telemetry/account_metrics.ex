defmodule TymeslotWeb.Telemetry.AccountMetrics do
  @moduledoc """
  Accounts: sign-in, verification and onboarding.
  """

  import Telemetry.Metrics

  alias TymeslotWeb.Telemetry

  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    Telemetry.tab(
      [
        counter("tymeslot.auth.login_completed.count", tags: [:method]),
        counter("tymeslot.auth.email_verified.count"),
        counter("tymeslot.onboarding.completed.count")
      ],
      "accounts"
    )
  end
end
