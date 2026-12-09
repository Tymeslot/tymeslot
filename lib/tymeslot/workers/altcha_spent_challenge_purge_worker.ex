defmodule Tymeslot.Workers.AltchaSpentChallengePurgeWorker do
  @moduledoc """
  Hourly job that deletes spent ALTCHA challenges once they have expired.

  An expired challenge is rejected on its own, so its row no longer guards
  anything. The five-minute grace covers clock skew between nodes. A missed
  run only lets a small table grow, so this is not a critical worker.
  """

  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 30 * 60]
  require Logger

  alias Tymeslot.Clock
  alias Tymeslot.Security.Captcha.SpentChallengeQueries

  @grace_seconds 300

  @impl Oban.Worker
  def perform(_job) do
    cutoff = DateTime.add(Clock.utc_now(), -@grace_seconds, :second)
    deleted_count = SpentChallengeQueries.purge_expired(cutoff)

    Logger.info("ALTCHA spent challenge purge completed", deleted_count: deleted_count)

    :ok
  end
end
