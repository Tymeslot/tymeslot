defmodule Tymeslot.Test.JobIdsTest do
  @moduledoc """
  `Oban.Testing.perform_job/3` runs a job that has no row, under an id from
  `System.unique_integer/1`. A worker that rereads its own row by id must find
  nothing there, never the row of another job the test enqueued.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :dev_support
  @moduletag :workers

  alias Tymeslot.Workers.SyncExchangeCalendarWorker

  test "an enqueued job's id is out of reach of the ids perform_job makes up" do
    args = %{"calendar_integration_id" => 1}
    assert {:ok, enqueued} = Oban.insert(SyncExchangeCalendarWorker.new(args))

    assert enqueued.id > 1_000_000_000_000
    assert build_job(SyncExchangeCalendarWorker, args).id < 1_000_000_000_000
  end
end
