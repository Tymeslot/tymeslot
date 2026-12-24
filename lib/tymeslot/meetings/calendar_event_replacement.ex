defmodule Tymeslot.Meetings.CalendarEventReplacement do
  @moduledoc """
  Replaces a meeting's calendar event with a new one written from the meeting
  as it now stands, for an event carrying something no update can take off it.

  Run by `Tymeslot.Workers.CalendarEventWorker` (the `"replace"` action), and
  returns the same results as the create, update and delete flows in
  `Tymeslot.Meetings.CalendarEventSync`, whose update it falls back to when
  there is nothing left to replace.
  """

  import Tymeslot.Integrations.Video.EventRoom, only: [is_event_room: 2]

  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.Integrations.Calendar.Events, as: CalendarEvents
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.CalendarEventBuilder
  alias Tymeslot.Meetings.CalendarEventCache
  alias Tymeslot.Meetings.CalendarEventConference
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Meetings.CalendarEventSync
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Repo
  require Logger

  @doc """
  Replaces the meeting's calendar event `event_id` with a new one written from
  the meeting as it now stands, then deletes the old one.

  For an event carrying something no update can take off it: a Microsoft
  Teams meeting attached to the booking's own Outlook event, which Graph keeps
  once `isOnlineMeeting` is set. A booking moved to another location would
  otherwise keep offering the Teams link from the organiser's calendar.

  The order is what keeps the booking alive. The new event is written and its
  id persisted before the old one is deleted, so by the time inbound sync
  hears of the deletion nothing links the old event to the meeting any more,
  and it is not read as the booking having been deleted externally
  (`Tymeslot.Meetings.ExternalCalendarChanges`). A retry after the new event
  was recorded finds the meeting no longer on `event_id` and only deletes it.

  Nothing is replaced when the meeting holds a room on `event_id` again (the
  booking moved back to Teams before this ran), which is an ordinary update,
  or when it no longer expects a calendar event, whose own delete job removes
  the event. Both are checked again under the meeting's row lock before the
  new event is recorded, since a room can be attached to `event_id` while the
  new event is being written; the new event is then deleted again.

  A Google event is not replaced: its Meet conference is taken off in place
  (`Tymeslot.Meetings.CalendarEventConference`).

  `:ok` says the booking was written to its event as it stands. `:skipped` says
  this run wrote none of it, though it may have deleted the old event.
  """
  @spec replace(term(), String.t(), pos_integer()) :: :ok | :skipped | {:error, term()}
  def replace(meeting_id, event_id, attempt) do
    case MeetingQueries.get_meeting(meeting_id) do
      {:ok, meeting} ->
        ErrorTracking.put_context(user_id: meeting.organizer_user_id)
        replace_event(meeting, event_id, attempt)

      {:error, :not_found} ->
        {:error, :meeting_not_found}
    end
  end

  defp replace_event(meeting, event_id, attempt) do
    case replacement_step(meeting, event_id) do
      :replace -> replace_or_clear(meeting, event_id, attempt)
      step -> run_replacement_step(step, meeting, event_id, attempt)
    end
  end

  defp replace_or_clear(meeting, event_id, attempt) do
    if CalendarEventConference.google?(meeting),
      do: clear_conference(meeting, event_id, attempt),
      else: create_replacement(meeting, event_id, attempt)
  end

  # Judged again from the meeting as it stands under the conference lock
  # (`CalendarEventConference.clear_under_lock/2`).
  defp clear_conference(meeting, event_id, attempt) do
    decide = fn current -> with :replace <- replacement_step(current, event_id), do: :clear end

    case CalendarEventConference.clear_under_lock(meeting.id, decide) do
      {:skipped, step} -> run_replacement_step(step, meeting, event_id, attempt)
      result -> CalendarEventSync.settle_if_unauthorized(result, meeting)
    end
  end

  # What replacing `event_id` still takes, judged from `meeting` as it stands.
  # Asked twice: on the meeting the job read, and again under the row lock
  # before the new event is recorded, since the video queue does not wait for
  # this one and can attach a room to `event_id` while the new event is being
  # written.
  defp replacement_step(%{video_room_id: room_id}, event_id)
       when is_event_room(room_id, event_id),
       do: :update

  defp replacement_step(%{provider_event_id: event_id} = meeting, event_id) do
    if MeetingState.expects_calendar_event?(meeting), do: :replace, else: :skip
  end

  # Recorded on an earlier attempt: only the old event is left to delete.
  defp replacement_step(_meeting, _event_id), do: :delete

  defp run_replacement_step(:update, meeting, _event_id, attempt),
    do: CalendarEventSync.update(meeting.id, attempt)

  defp run_replacement_step(:skip, meeting, _event_id, _attempt) do
    Logger.info("Meeting no longer expects a calendar event, skipping replacement",
      meeting_id: meeting.id
    )

    :skipped
  end

  defp run_replacement_step(:delete, meeting, event_id, _attempt) do
    with :ok <- delete_replaced_event(meeting, event_id), do: :skipped
  end

  defp create_replacement(meeting, event_id, attempt) do
    Logger.info("Replacing calendar event", meeting_id: meeting.id)

    event_data =
      meeting
      |> CalendarEventBuilder.build_event_data(Meetings.people_for_calendar(meeting))
      |> CalendarEventMapping.with_creation_key(meeting)

    case CalendarEvents.create_event(event_data, meeting) do
      {:ok, created} -> finish_replacement(meeting, event_id, created, attempt)
      error -> CalendarEventSync.settle_if_unauthorized(error, meeting)
    end
  end

  defp finish_replacement(meeting, event_id, created, attempt) do
    case record_replacement(meeting, event_id, created) do
      {:ok, :recorded} ->
        delete_replaced_event(meeting, event_id)

      # The meeting moved on while the new event was written, most often a
      # room attached to `event_id` meanwhile: the new event is not needed.
      {:ok, step} ->
        Logger.info("Meeting changed while its replacement event was written, deleting it",
          meeting_id: meeting.id
        )

        CalendarEventMapping.discard(meeting, created)
        run_replacement_step(step, meeting, event_id, attempt)

      {:error, reason} ->
        CalendarEventMapping.compensate_orphan(meeting, created)
        {:error, reason}
    end
  end

  # The old id is cleared in the same write that records the new event, so
  # the meeting stops pointing at it whatever the new event is keyed by.
  defp record_replacement(meeting, event_id, created) do
    Repo.transaction(fn ->
      with {:ok, locked} <- MeetingQueries.get_meeting_for_update(meeting.id),
           :replace <- replacement_step(locked, event_id),
           :ok <- CalendarEventMapping.persist(locked, created, %{provider_event_id: nil}) do
        :recorded
      else
        {:error, :not_found} -> Repo.rollback(:meeting_not_found)
        {:error, reason} -> Repo.rollback(reason)
        step -> step
      end
    end)
  end

  # `meeting` still names the calendar the old event lives in. Once it is
  # gone, its cached copy goes too: nothing links it to the meeting now, so
  # until inbound sync drops it the grid would show it beside the booking.
  defp delete_replaced_event(meeting, event_id) do
    case CalendarEvents.delete_event(event_id, meeting) do
      {:error, reason} = error when reason != :not_found ->
        CalendarEventSync.settle_if_unauthorized(error, meeting)

      _deleted ->
        Logger.info("Replaced calendar event deleted", meeting_id: meeting.id)
        CalendarEventCache.forget(meeting, event_id)
    end
  end
end
