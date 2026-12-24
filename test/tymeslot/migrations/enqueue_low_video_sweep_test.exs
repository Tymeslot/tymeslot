defmodule Tymeslot.Migrations.EnqueueLowVideoSweepTest do
  @moduledoc """
  Covers `20261222154650_enqueue_low_video_sweep`, which queues the one-off deletion
  of the low-quality copies of uploaded videos, so an upgraded install loses
  them on its first boot.

  Driven from `priv` through `MigrationRunner`, inside the sandbox: the
  migration only inserts and deletes an `oban_jobs` row, so it is rolled back
  with the test.
  """

  # The upload directory is application config, which the chain test points
  # at its own directory.
  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :database
  @moduletag :migrations
  @moduletag :themes
  @moduletag sync: [:migrations, :app_env, :file_system]

  alias Tymeslot.Test.MigrationRunner
  alias Tymeslot.Test.UploadRoot
  alias Tymeslot.Workers.LowVideoSweepWorker

  @version 20_261_222_154_650

  test "queues one sweep on the media processing queue, however often it is applied" do
    MigrationRunner.rerun!(@version)
    MigrationRunner.replay!(@version)

    assert [%Oban.Job{queue: "media_processing", args: %{}, max_attempts: 3}] =
             all_enqueued(worker: LowVideoSweepWorker)
  end

  test "rolling back withdraws a sweep that has not started" do
    MigrationRunner.rerun!(@version)
    MigrationRunner.down!(@version)

    assert all_enqueued(worker: LowVideoSweepWorker) == []
  end

  test "the queued job deletes the low copy of a video uploaded before the upgrade" do
    UploadRoot.isolate("enqueue_low_video_sweep")
    directory = UploadRoot.path("themes/7/2/videos")
    File.mkdir_p!(directory)
    File.write!(Path.join(directory, "clip.mp4"), "original")
    File.write!(Path.join(directory, "clip-low.mp4"), "low")

    insert(:theme_customization,
      theme_id: "2",
      background_type: "video",
      background_value: "custom",
      background_video_path: "themes/7/2/videos/clip.mp4"
    )

    MigrationRunner.rerun!(@version)

    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :media_processing)
    assert File.ls!(directory) == ["clip.mp4"]
  end
end
