defmodule Tymeslot.Workers.LowVideoSweepWorker do
  @moduledoc """
  Runs `Tymeslot.ThemeCustomizations.LowVideoSweep` once in the background,
  deleting the low-quality copies of uploaded theme videos that no browser
  plays.

  The job is queued by the `enqueue_low_video_sweep` migration, so an
  upgraded install runs it on its first boot after the upgrade and never
  again. It shares the queue of the video conversions, which runs one job at
  a time, so it never meets one half-way.

  A file that cannot be deleted is reported to the operator and does not fail
  the job. A crash part-way through is retried, which is safe because the
  sweep is idempotent.
  """

  use Oban.Worker,
    queue: :media_processing,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete]

  alias Tymeslot.ThemeCustomizations.LowVideoSweep

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    _report = LowVideoSweep.run()
    :ok
  end
end
