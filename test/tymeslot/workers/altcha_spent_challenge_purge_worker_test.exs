defmodule Tymeslot.Workers.AltchaSpentChallengePurgeWorkerTest do
  use Tymeslot.DataCase, async: true

  @moduletag :workers

  use Oban.Testing, repo: Tymeslot.Repo

  alias Tymeslot.Security.Captcha.{SpentChallengeQueries, SpentChallengeSchema}
  alias Tymeslot.Workers.AltchaSpentChallengePurgeWorker

  test "the worker purges with a five-minute grace" do
    now = DateTime.utc_now()
    :ok = SpentChallengeQueries.spend("two-minutes", DateTime.add(now, -120, :second))
    :ok = SpentChallengeQueries.spend("ten-minutes", DateTime.add(now, -600, :second))

    assert :ok = perform_job(AltchaSpentChallengePurgeWorker, %{})

    assert ["two-minutes"] = Repo.all(from s in SpentChallengeSchema, select: s.signature)
  end
end
