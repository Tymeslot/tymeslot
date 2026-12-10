defmodule Tymeslot.Workers.OrphanedVideoRoomScanWorker do
  @moduledoc """
  Daily scan for released meetings (cancelled, or expired unanswered) whose
  provider-side video room was never deleted, because its delete failed or no
  integration could reach it. Re-enqueuing `Tymeslot.Workers.VideoSyncWorker` is
  enough: it resolves the integration through
  `Tymeslot.Integrations.Video.IntegrationResolver`, so a room becomes reachable
  again if the user reconnects that provider within 30 days of its release.
  Until then a room that stays unreachable is logged on each scan; past it,
  the scan stops looking for it.

  The scan converges because a successful provider delete clears
  `video_room_id`: a released meeting still carrying one is genuinely
  outstanding work, not simply a meeting that once had a room.

  Mirrors `Tymeslot.Workers.VideoRoomRecoveryScanWorker`, which handles the
  opposite failure — meetings missing a room they should have.
  """

  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 60]

  alias Tymeslot.Meetings.MeetingListQueries
  alias Tymeslot.Workers.VideoSyncWorker

  require Logger

  # Releasing a booking enqueues its own delete job with five attempts and a backoff
  # chain of roughly ten minutes. Waiting an hour keeps the scan from racing a
  # job that is still retrying.
  @settle_seconds 3600

  # How long after its release (cancellation, or the end of an expired meeting)
  # a room is still retried. Past it, a room nothing can reach stops occupying
  # the scan's window.
  @lookback_days 30

  @impl Oban.Worker
  def perform(_job) do
    now = DateTime.utc_now()

    meetings =
      MeetingListQueries.list_released_with_video_room(
        DateTime.add(now, -@settle_seconds, :second),
        DateTime.add(now, -@lookback_days, :day)
      )

    enqueued =
      Enum.count(meetings, fn meeting ->
        match?({:ok, _status}, VideoSyncWorker.enqueue(meeting.id, "delete"))
      end)

    Logger.info("Orphaned video room scan completed",
      total_meetings: length(meetings),
      enqueued: enqueued
    )

    :ok
  end
end
