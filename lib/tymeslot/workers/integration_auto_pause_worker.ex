defmodule Tymeslot.Workers.IntegrationAutoPauseWorker do
  @moduledoc """
  Daily Oban cron job running `Tymeslot.Integrations.HealthCheck.AutoPause`.
  """

  use Oban.Worker,
    queue: :calendar_integrations,
    max_attempts: 3,
    priority: 3

  alias Tymeslot.Integrations.HealthCheck.AutoPause

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: AutoPause.run()
end
