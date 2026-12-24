defmodule Tymeslot.Repo.Migrations.EnqueueMeetingTypeAddressRepair do
  use Ecto.Migration

  # Queues `Tymeslot.MeetingTypes.AddressRepair` once, so an upgraded install
  # separates the meeting types sharing an address on its first boot. A fresh
  # install gets the job too, and it finds nothing to do.
  #
  # The repair keeps each address with the type it opens today, which depends on
  # the feature checker the deployment configures. That needs the running
  # application; a migration has only this repo.
  #
  # Inserted straight into `oban_jobs`, and as a migration rather than a boot
  # hook, for the reasons `20261002073024_enqueue_upload_metadata_sweep` gives.
  # The worker is named as a string so that this file keeps compiling if the
  # module is ever renamed.

  @worker "Tymeslot.Workers.RepairMeetingTypeAddressesWorker"
  @pending_states "('available', 'scheduled', 'executing', 'retryable', 'suspended')"

  def up do
    # One row in a table this migration does not lock, guarded against a
    # second application.
    # excellent_migrations:safety-assured-for-next-line raw_sql_executed
    execute("""
    INSERT INTO oban_jobs (state, queue, worker, args, max_attempts)
    SELECT 'available', 'default', '#{@worker}', '{}'::jsonb, 5
    WHERE NOT EXISTS (
      SELECT 1 FROM oban_jobs
      WHERE worker = '#{@worker}' AND state IN #{@pending_states}
    )
    """)
  end

  # Withdraws the job if it has not started yet. Links already given stay, as
  # they may have been shared since.
  def down do
    # Matches at most the one row `up` inserted.
    # excellent_migrations:safety-assured-for-next-line raw_sql_executed
    execute("""
    DELETE FROM oban_jobs
    WHERE worker = '#{@worker}' AND state IN ('available', 'scheduled', 'retryable')
    """)
  end
end
