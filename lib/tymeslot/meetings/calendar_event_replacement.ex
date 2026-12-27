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
  alias Tymeslot.Integrations.Calendar.MovedEvent
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.CalendarEventBuilder
  alias Tymeslot.Meetings.CalendarEventCache
  alias Tymeslot.Meetings.CalendarEventConference
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Meetings.CalendarEventSync
  alias Tymeslot.Meetings.CalendarWriteTiming
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Repo
  require Logger

  # The event to replace. `ical_uid` tells it from any other once the host has
  # moved it to another calendar and Outlook has given it another id.
  @typep replaced :: %{id: String.t(), ical_uid: String.t() | nil}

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
  booking moved back to Teams before this ran), which is an ordinary update, or
  when it no longer expects a calendar event, whose events are then deleted as
  its own delete job deletes them. Both are checked again under the meeting's
  row lock before the new event is recorded, since a room can be attached to
  `event_id` while the new event is being written; the new event is then deleted
  again.

  `ical_uid` is the iCalendar UID of `event_id`, where known. An event the host
  has moved to another calendar meanwhile, where it has another id, is still
  replaced when the meeting has followed it there, and deleted where it is.

  A Google event is not replaced: its Meet conference is taken off in place
  (`Tymeslot.Meetings.CalendarEventConference`).

  `:ok` says the booking was written to its event as it stands. `:skipped` says
  this run wrote none of it, though it may have deleted the old event.

  With `waited?: true` in `opts` the write was held up, so the event it replaces
  is read first: the new one is written where the host has moved that
  (`Tymeslot.Meetings.CalendarWriteTiming`).
  """
  @spec replace(term(), String.t(), pos_integer(), String.t() | nil, [
          CalendarEventSync.option()
        ]) :: :ok | :skipped | {:error, term()}
  def replace(meeting_id, event_id, attempt, ical_uid \\ nil, opts \\ []) do
    case MeetingQueries.get_meeting(meeting_id) do
      {:ok, meeting} ->
        ErrorTracking.put_context(user_id: meeting.organizer_user_id)
        run = %{attempt: attempt, waited?: opts[:waited?] == true}
        replace_event(meeting, replaced(meeting, event_id, ical_uid), run)

      {:error, :not_found} ->
        {:error, :meeting_not_found}
    end
  end

  # A UID only the last sync knows is asked for while the meeting is still on
  # the event. Later there is no telling whether the meeting has been given
  # another event or has followed this one, which must not be deleted then.
  @spec replaced(map(), String.t(), String.t() | nil) :: replaced()
  defp replaced(%{provider_event_id: event_id} = meeting, event_id, nil),
    do: %{id: event_id, ical_uid: MovedEvent.ical_uid(meeting, event_id)}

  defp replaced(_meeting, event_id, ical_uid), do: %{id: event_id, ical_uid: ical_uid}

  defp replace_event(meeting, replaced, run) do
    case replacement_step(meeting, replaced) do
      :replace -> replace_or_clear(meeting, replaced, run)
      step -> run_replacement_step(step, meeting, replaced, run)
    end
  end

  defp replace_or_clear(meeting, replaced, run) do
    if CalendarEventConference.google?(meeting),
      do: clear_conference(meeting, replaced, run),
      else: create_replacement(meeting, replaced, run)
  end

  # Judged again from the meeting as it stands under the conference lock
  # (`CalendarEventConference.clear_under_lock/2`).
  defp clear_conference(meeting, replaced, run) do
    decide = fn current -> with :replace <- replacement_step(current, replaced), do: :clear end

    case CalendarEventConference.clear_under_lock(meeting.id, decide, run.waited?) do
      {:skipped, step} -> run_replacement_step(step, meeting, replaced, run)
      result -> CalendarEventSync.settle_if_unauthorized(result, meeting)
    end
  end

  # What replacing the event still takes, judged from `meeting` as it stands.
  # Asked twice: on the meeting the job read, and again under the row lock
  # before the new event is recorded, since the video queue does not wait for
  # this one and can attach a room to `event_id` while the new event is being
  # written.
  defp replacement_step(meeting, replaced) do
    carried? = on_event?(meeting, replaced)
    event_id = if carried?, do: meeting.provider_event_id, else: replaced.id

    cond do
      room_on_event?(meeting, event_id) -> :update
      # Recorded on an earlier attempt: only the old event is left to delete.
      not carried? -> :delete
      MeetingState.expects_calendar_event?(meeting) -> :replace
      true -> :skip
    end
  end

  defp room_on_event?(%{video_room_id: room_id}, event_id), do: is_event_room(room_id, event_id)

  # By its UID, a meeting that has followed the event to another calendar.
  defp on_event?(%{provider_event_id: event_id}, %{id: event_id}), do: true
  defp on_event?(_meeting, %{ical_uid: nil}), do: false
  defp on_event?(meeting, %{ical_uid: uid}), do: meeting.provider_event_ical_uid == uid

  defp run_replacement_step(:update, meeting, _replaced, run),
    do: CalendarEventSync.update(meeting.id, run.attempt, waited?: run.waited?)

  # An earlier attempt may have written the new event without hearing back, and
  # after the meeting's own deletion ran, so that is done once more: it finds
  # such an event by the key of its create.
  defp run_replacement_step(:skip, meeting, _replaced, run) do
    Logger.info("Meeting no longer expects a calendar event, deleting what a replacement wrote",
      meeting_id: meeting.id
    )

    with :ok <- CalendarEventSync.delete(meeting.id, run.attempt), do: :skipped
  end

  defp run_replacement_step(:delete, meeting, replaced, _run) do
    with :ok <- delete_replaced_event(meeting, replaced), do: :skipped
  end

  defp create_replacement(meeting, replaced, run) do
    Logger.info("Replacing calendar event", meeting_id: meeting.id)

    event_data =
      meeting
      |> CalendarEventBuilder.build_event_data(Meetings.people_for_calendar(meeting))
      |> CalendarEventMapping.with_creation_key(meeting)

    with {:ok, event_data, outcome} <-
           CalendarWriteTiming.settle(meeting, event_data, run.waited?),
         {:ok, created} <- CalendarEvents.create_event(event_data, meeting) do
      written = fn -> CalendarWriteTiming.written(meeting, event_data, outcome) end
      finish_replacement(meeting, replaced, {created, written}, run)
    else
      error -> CalendarEventSync.settle_if_unauthorized(error, meeting)
    end
  end

  defp finish_replacement(meeting, replaced, {created, written}, run) do
    case record_replacement(meeting, replaced, created) do
      {:ok, :recorded} ->
        :ok = written.()
        delete_replaced_event(meeting, replaced)

      # The meeting moved on while the new event was written, most often a
      # room attached to `event_id` meanwhile: the new event is not needed.
      {:ok, step} ->
        Logger.info("Meeting changed while its replacement event was written, deleting it",
          meeting_id: meeting.id
        )

        CalendarEventMapping.discard(meeting, created)
        run_replacement_step(step, meeting, replaced, run)

      {:error, reason} ->
        CalendarEventMapping.compensate_orphan(meeting, created)
        {:error, reason}
    end
  end

  # The old id is cleared in the same write that records the new event, so
  # the meeting stops pointing at it whatever the new event is keyed by.
  defp record_replacement(meeting, replaced, created) do
    Repo.transaction(fn ->
      with {:ok, locked} <- MeetingQueries.get_meeting_for_update(meeting.id),
           :replace <- replacement_step(locked, replaced),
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
  defp delete_replaced_event(meeting, %{id: event_id, ical_uid: ical_uid}) do
    case CalendarEvents.delete_event(event_id, meeting, ical_uid: ical_uid) do
      {:error, reason} = error when reason != :not_found ->
        CalendarEventSync.settle_if_unauthorized(error, meeting)

      _deleted ->
        Logger.info("Replaced calendar event deleted", meeting_id: meeting.id)
        CalendarEventCache.forget(meeting, event_id)
    end
  end
end
