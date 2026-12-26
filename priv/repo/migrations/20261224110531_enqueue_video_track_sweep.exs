defmodule Tymeslot.Repo.Migrations.EnqueueVideoTrackSweep do
  use Ecto.Migration

  # Queues `Tymeslot.Media.UploadMetadataSweep` once more. A video's data and
  # subtitle tracks, where action cameras and drones record their position,
  # are removed from uploads since this release; files stored before it still
  # carry theirs and are served publicly. A file with nothing left to remove is
  # not written to, so everything already swept costs one read.
  #
  # Inserted straight into `oban_jobs`, and as a migration rather than a boot
  # hook, for the reasons `20261002073024_enqueue_upload_metadata_sweep` gives.
  # An install upgrading past both migrations at once gets one job: the guard
  # finds the one the earlier migration queued, and that one runs this release's
  # sweep. The worker is named as a string so that this file keeps compiling if
  # the module is ever renamed.

  @worker "Tymeslot.Workers.UploadMetadataSweepWorker"
  @pending_states "('available', 'scheduled', 'executing', 'retryable', 'suspended')"

  def up do
    # One row in a table this migration does not lock, guarded against a
    # second application.
    # excellent_migrations:safety-assured-for-next-line raw_sql_executed
    execute("""
    INSERT INTO oban_jobs (state, queue, worker, args, max_attempts)
    SELECT 'available', 'media_processing', '#{@worker}', '{}'::jsonb, 3
    WHERE NOT EXISTS (
      SELECT 1 FROM oban_jobs
      WHERE worker = '#{@worker}' AND state IN #{@pending_states}
    )
    """)
  end

  # Withdraws the job if it has not started yet; a sweep already run cannot be
  # undone, and needs no undoing.
  def down do
    # Matches at most the one row `up` inserted.
    # excellent_migrations:safety-assured-for-next-line raw_sql_executed
    execute("""
    DELETE FROM oban_jobs
    WHERE worker = '#{@worker}' AND state IN ('available', 'scheduled', 'retryable')
    """)
  end
end
