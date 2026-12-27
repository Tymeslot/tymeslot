defmodule Tymeslot.Workers.OneOffEventArchiveWorker do
  @moduledoc """
  Daily job that archives the one-off events whose sessions are over
  (`Tymeslot.MeetingTypes.OneOffEvents.archive_finished/1`), so they stop
  counting towards their host's total of meeting types. It only sets a
  flag: nobody is emailed and no calendar is written, so its first run
  archives every event already past at once without anyone noticing.

  An event may have been the last to book into a calendar that refused a
  booking, whose connection then takes bookings again
  (`Tymeslot.Integrations.Calendar.WriteRefusalRelease`). Every standing
  refusal is looked at, not only those of the events just archived, so that a
  run cut short is made up for by its retry.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [period: 3600]

  require Logger

  alias Tymeslot.Integrations.Calendar.WriteRefusalRelease
  alias Tymeslot.MeetingTypes.OneOffEvents

  @impl Oban.Worker
  def perform(_job) do
    count = OneOffEvents.archive_finished()
    released = WriteRefusalRelease.release_all_unused()

    Logger.info("Finished one-off events archived", archived: count, refusals_ended: released)
    :ok
  end
end
