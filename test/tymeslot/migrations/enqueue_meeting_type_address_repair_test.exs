defmodule Tymeslot.Migrations.EnqueueMeetingTypeAddressRepairTest do
  @moduledoc """
  Covers `20261223211406_enqueue_meeting_type_address_repair`, which queues
  the one-off repair of meeting types sharing an address, so an upgraded
  install separates them on its first boot.

  The migration only inserts and deletes an `oban_jobs` row, so it is rolled
  back with the test.
  """

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :database
  @moduletag :migrations
  @moduletag :meeting_types
  @moduletag sync: :migrations

  alias Tymeslot.MeetingTypes
  alias Tymeslot.Repo
  alias Tymeslot.Test.MigrationRunner
  alias Tymeslot.Workers.RepairMeetingTypeAddressesWorker

  @version 20_261_223_211_406

  test "queues one repair, however often it is applied" do
    MigrationRunner.rerun!(@version)
    MigrationRunner.replay!(@version)

    assert [%Oban.Job{queue: "default", args: %{}, max_attempts: 5}] =
             all_enqueued(worker: RepairMeetingTypeAddressesWorker)
  end

  test "rolling back withdraws a repair that has not started" do
    MigrationRunner.rerun!(@version)
    MigrationRunner.down!(@version)

    assert all_enqueued(worker: RepairMeetingTypeAddressesWorker) == []
  end

  test "the queued job separates types saved with one address before the upgrade" do
    user = insert(:user)
    first = insert(:meeting_type, user: user, name: "1:1 Coaching", sort_order: 0)
    second = insert(:meeting_type, user: user, name: "1-1 Coaching", sort_order: 1)

    MigrationRunner.rerun!(@version)
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :default)

    assert MeetingTypes.find_by_slug(user.id, "1-1-coaching").id == first.id

    link = Repo.reload!(second).slug
    assert MeetingTypes.find_by_slug(user.id, link).id == second.id
  end
end
