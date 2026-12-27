defmodule Tymeslot.Migrations.EnqueueVideoTrackSweepTest do
  @moduledoc """
  Covers `20261224110531_enqueue_video_track_sweep`, which queues the upload
  sweep again so that videos stored with a camera's GPS or subtitle track lose
  it on the first boot after the upgrade.

  Driven from `priv` through `MigrationRunner`, inside the sandbox, as
  `Tymeslot.Migrations.EnqueueUploadMetadataSweepTest` is.
  """

  # The upload directory is application config, which the chain test points
  # at its own directory.
  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :database
  @moduletag :migrations
  @moduletag :security
  @moduletag sync: [:migrations, :app_env, :file_system]

  alias Tymeslot.Test.MediaFixtures
  alias Tymeslot.Test.MigrationRunner
  alias Tymeslot.Test.UploadRoot
  alias Tymeslot.Workers.UploadMetadataSweepWorker

  @version 20_261_224_110_531
  @first_sweep_version 20_261_002_073_024

  test "queues the sweep on the media processing queue" do
    MigrationRunner.rerun!(@version)

    assert [%Oban.Job{queue: "media_processing", args: %{}, max_attempts: 3}] =
             all_enqueued(worker: UploadMetadataSweepWorker)
  end

  test "queues one sweep for an install that upgrades past both migrations" do
    MigrationRunner.rerun!(@first_sweep_version)
    MigrationRunner.rerun!(@version)

    assert [_job] = all_enqueued(worker: UploadMetadataSweepWorker)
  end

  test "rolling back withdraws a sweep that has not started" do
    MigrationRunner.rerun!(@version)
    MigrationRunner.down!(@version)

    assert all_enqueued(worker: UploadMetadataSweepWorker) == []
  end

  @tag :tmp_dir
  test "the queued job removes the tracks from an upload and its WebM copy", %{
    tmp_dir: upload_dir
  } do
    UploadRoot.point_at(upload_dir)
    videos = Path.join(upload_dir, "themes/7/1/videos")
    File.mkdir_p!(videos)

    paths =
      for {name, fixture} <- [
            {"clip.mp4", "gps_track.mp4"},
            {"clip-desktop.webm", "gps_track.webm"}
          ] do
        path = Path.join(videos, name)
        File.cp!(MediaFixtures.path(fixture), path)
        path
      end

    assert Enum.reject(paths, &(File.read!(&1) =~ "51.5007")) == []

    MigrationRunner.rerun!(@version)

    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :media_processing)
    assert Enum.filter(paths, &(File.read!(&1) =~ "51.5007")) == []
  end
end
