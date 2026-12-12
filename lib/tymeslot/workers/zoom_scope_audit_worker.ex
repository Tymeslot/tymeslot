defmodule Tymeslot.Workers.ZoomScopeAuditWorker do
  @moduledoc """
  Nightly Oban cron job running
  `Tymeslot.Integrations.Video.Providers.ZoomProvider.ScopeAudit`.
  """

  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 60]

  alias Tymeslot.Integrations.Video.Providers.ZoomProvider.ScopeAudit

  @impl Oban.Worker
  def perform(_job), do: ScopeAudit.run()
end
