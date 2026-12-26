defmodule Tymeslot.Meetings.ExternalDeletion do
  @moduledoc """
  Cancels a booking whose calendar event was deleted outside Tymeslot.

  The deletion is recorded first (`calendar_sync_status: :externally_deleted`),
  so that of two reports of it only one cancels the booking and tells its guest.
  A provider may never report it again, so the record is written together with a
  job (`Tymeslot.Meetings.Workers.ExternalDeletionWorker`) that cancels the
  booking later should this process stop in between or the cancellation fail. A
  caller that gives up its own trace of the deletion records it in the same
  transaction, and cancels once that has committed (`cancel_recorded/1`).

  A booking recorded as deleted with no such job is left alone: its deletion may
  lie far back.
  """

  require Logger

  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.Bookings.Telemetry
  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Meetings.MeetingCalendarQueries
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Meetings.Workers.ExternalDeletionWorker
  alias Tymeslot.Repo

  @doc """
  Records that the event of `meeting` was deleted, and queues the job that
  cancels the booking should its caller not. Without the job when it cannot be
  queued: the caller cancels as soon as it can either way.

  The deletion is of the event `meeting` names, at the time it has there. A
  booking given another event or time since it was read is `:moved_on`, and
  nothing is recorded: a reschedule queues the write of its event along with the
  new time. That is decided under the row's lock, so no new time slips in
  between.

  Makes no request and tells nobody, so it may run in a caller's transaction.
  """
  @spec record(Meeting.t()) ::
          {:ok, Meeting.t()} | {:ok, :already_set | :moved_on} | {:error, term()}
  def record(%Meeting{} = meeting) do
    {:ok, recorded} =
      Repo.transaction(fn ->
        with {:ok, current} <- MeetingQueries.get_meeting_for_update(meeting.id),
             :ok <- check_unmoved(current, meeting),
             {:ok, %Meeting{} = marked} = result <- mark(current) do
          queue_retry(marked)
          result
        end
      end)

    recorded
  end

  defp check_unmoved(current, meeting) do
    if deletion(current) == deletion(meeting), do: :ok, else: {:ok, :moved_on}
  end

  # A refused job must not undo the mark, nor the transaction of a caller.
  defp queue_retry(marked) do
    with {:error, reason} <- ExternalDeletionWorker.enqueue(marked, deletion(marked)) do
      Logger.warning("Could not queue the retry of an external deletion's cancellation",
        meeting_id: marked.id,
        error: LogFormat.reason(reason)
      )
    end
  end

  defp mark(meeting),
    do:
      MeetingCalendarQueries.update_calendar_sync_status_if_changed(
        meeting.id,
        :externally_deleted
      )

  @doc """
  Cancels `meeting`, recorded as deleted, and tells both parties. A failure
  keeps the record, for the queued job to try again.
  """
  @spec cancel(Meeting.t()) :: :ok | {:error, term()}
  def cancel(%Meeting{} = meeting) do
    case Cancel.execute_external(meeting) do
      {:ok, _cancelled} ->
        Telemetry.external_change(:externally_deleted)

      # Cancelled through some other path while this deletion was being
      # handled; that path already told everyone, so there is nothing to retry.
      {:error, :already_cancelled} ->
        Telemetry.external_change(:externally_deleted)

      {:error, reason} ->
        Logger.warning("Could not cancel a booking whose event was deleted; trying again later",
          meeting_id: meeting.id,
          reason: LogFormat.reason(reason)
        )

        {:error, reason}
    end
  end

  @doc """
  Cancels `recorded`, as `record/1` returned it in a transaction since
  committed, when that is still owed (`resume/2`).
  """
  @spec cancel_recorded(Meeting.t()) :: :ok | {:error, term()}
  def cancel_recorded(%Meeting{} = recorded), do: resume(recorded.id, deletion(recorded))

  @doc """
  Cancels the booking `meeting_id` when that is still owed for `deletion`, as
  `record/1` named it. A booking cancelled, moved or given another event since
  owes nothing, and one whose time is over is left as it is.
  """
  @spec resume(String.t(), String.t()) :: :ok | {:error, term()}
  def resume(meeting_id, deletion) do
    case MeetingQueries.get_meeting(meeting_id) do
      {:ok, meeting} -> if owed?(meeting, deletion), do: cancel(meeting), else: :ok
      {:error, :not_found} -> :ok
    end
  end

  defp owed?(meeting, deletion) do
    meeting.calendar_sync_status == :externally_deleted and
      deletion(meeting) == deletion and
      MeetingState.expects_calendar_event?(meeting) and
      not CalendarEventMapping.deleted?(meeting) and
      not slot_elapsed?(meeting)
  end

  # The event and the time it was deleted at, as a host is told of a missing one.
  defp deletion(meeting), do: CalendarEventMapping.missing_notice(meeting)

  @doc """
  Whether the time `meeting` was booked for is over.

  Such a meeting cannot usefully be updated or cancelled: the attendee cannot be
  offered a better time for a slot that is already history, and cancelling it
  would only mail both parties about a meeting that has been and gone. A full
  sync reads a year of events at once, so without this every divergence a
  calendar has accumulated would arrive as a batch of mail nobody can act on.
  """
  @spec slot_elapsed?(Meeting.t()) :: boolean()
  def slot_elapsed?(%Meeting{end_time: %DateTime{} = end_time}),
    do: DateTime.before?(end_time, Clock.utc_now())

  def slot_elapsed?(%Meeting{}), do: false
end
