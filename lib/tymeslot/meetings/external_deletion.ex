defmodule Tymeslot.Meetings.ExternalDeletion do
  @moduledoc """
  Cancels a booking whose calendar event was deleted outside Tymeslot.

  The deletion is recorded first (`calendar_sync_status: :externally_deleted`),
  so that of two reports of it only one cancels the booking and tells its guest.
  A provider may never report it again, so the record is written together with a
  job (`Tymeslot.Meetings.Workers.ExternalDeletionWorker`) that cancels the
  booking later should this process stop in between or the cancellation fail.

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
  cancels the booking should `cancel/1` not. Without the job when it cannot be
  queued: the caller cancels at once either way.
  """
  @spec record(Meeting.t()) :: {:ok, Meeting.t()} | {:ok, :already_set} | {:error, term()}
  def record(%Meeting{} = meeting) do
    recorded =
      Repo.transaction(fn ->
        with {:ok, %Meeting{} = marked} = result <- mark(meeting) do
          case ExternalDeletionWorker.enqueue(marked, deletion(marked)) do
            {:ok, _job} -> result
            {:error, reason} -> Repo.rollback({:not_queued, reason})
          end
        end
      end)

    case recorded do
      {:ok, result} ->
        result

      {:error, {:not_queued, reason}} ->
        Logger.warning("Could not queue the retry of an external deletion's cancellation",
          meeting_id: meeting.id,
          error: LogFormat.reason(reason)
        )

        mark(meeting)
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
