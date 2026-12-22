defmodule Tymeslot.Repo.Migrations.EnqueueLowVideoSweep do
  use Ecto.Migration

  # Queues `Tymeslot.ThemeCustomizations.LowVideoSweep` once, so an upgraded
  # install loses the `-low.mp4` copies of its uploaded videos on its first
  # boot, without anyone having to run it by hand. A fresh install gets the
  # job too, and it finds nothing to delete.
  #
  # Inserted straight into `oban_jobs`, and as a migration rather than a boot
  # hook, for the reasons `20261002073024_enqueue_upload_metadata_sweep` gives.
  # The worker is named as a string so that this file keeps compiling if the
  # module is ever renamed.

  @worker "Tymeslot.Workers.LowVideoSweepWorker"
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
