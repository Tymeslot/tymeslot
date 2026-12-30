defmodule Tymeslot.Config.RuntimeObanConfigTest do
  @moduledoc """
  Holds the job settings a release boots with to the checks made of them only
  at boot, where the test environment skips them: queue sizes against the
  database pool, and the lifeline that recovers interrupted jobs.
  """

  use ExUnit.Case, async: false

  @moduletag :infrastructure
  @moduletag :workers
  @moduletag sync: :system_env

  alias Tymeslot.Infrastructure.ObanQueues
  alias Tymeslot.Infrastructure.ObanRescue
  alias Tymeslot.Test.ProductionConfig

  setup do: ProductionConfig.restore_env_on_exit()

  # The image's pool is the smallest any deployment gets without asking for it.
  test "every queue fits the database pool of a Docker install left on its defaults" do
    config = release_config(%{"TYMESLOT_DOCKER_IMAGE" => "true"})
    queues = config[:oban_queues]

    assert Keyword.has_key?(queues, :emails)

    # Raises for a queue larger than the pool, as the boot does.
    assert ObanQueues.merge(queues, [],
             pool_size: config[Tymeslot.Repo][:pool_size],
             testing: Keyword.get(config[Oban], :testing, :disabled)
           ) == queues
  end

  test "an interrupted job is recovered, neither while it still works nor too late" do
    assert ObanRescue.check(release_config()[Oban]) == :ok
  end

  # The entries come from `:oban_crontab` at startup, so that development and
  # production cannot drift apart; the service only has to be on.
  test "the cron service is on, with no crontab of its own" do
    assert release_config()[Oban][:cron] == []
  end

  defp release_config(extra_env \\ %{}) do
    %{"PHX_HOST" => "cal.example.com"}
    |> Map.merge(extra_env)
    |> ProductionConfig.release()
    |> Keyword.get(:tymeslot)
  end
end
