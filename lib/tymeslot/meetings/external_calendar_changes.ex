defmodule Tymeslot.Meetings.ExternalCalendarChanges do
  @moduledoc """
  Applies externally detected calendar changes to the meeting lifecycle.

  When a calendar sync worker detects that a provider event linked to a
  Tymeslot meeting was deleted or modified externally, the Calendar context
  delegates here (via `Tymeslot.Meetings.ExternalCalendar.apply_external_calendar_change/5`).
  This module owns the meeting-side consequences: updating the
  `calendar_sync_status`, auto-cancelling the meeting on external deletion
  (`Tymeslot.Meetings.ExternalDeletion`, which also sees to a cancellation that
  failed or was cut short), notifying the host about external modifications and about
  a missing event that could not be proved deleted, and clearing the
  modification flag again once the two sides agree.

  Detection of changes stays in the Calendar context — this module never
  talks to calendar providers or the event cache.
  """

  require Logger

  alias Tymeslot.Availability
  alias Tymeslot.Bookings.Telemetry
  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Jobs
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Meetings.CalendarEventStandingQueries
  alias Tymeslot.Meetings.ExternalDeletion
  alias Tymeslot.Meetings.MeetingCalendarQueries
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Repo
  alias Tymeslot.Utils.UriUtils
  alias Tymeslot.Validation.Constraints
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.VideoSyncWorker

  @type signal :: :deleted | :modified

  @max_duration_minutes Constraints.duration_minutes_range().last

  @doc """
  Applies an external calendar change signal to the linked meeting, if any.

  - `calendar_integration_id` — the calendar integration the event belongs to
  - `provider_event_id` — the provider-native event ID (may be `nil` for CalDAV)
  - `uid` — the iCal UID of the event (may be `nil` for Outlook deleted events)
  - `signal` — `:deleted` or `:modified`

  Options:

  - `snapshot_at:` when the read that saw the change began. A `:modified`
    signal is dropped when Tymeslot's own write to the event completed at or
    after that instant, since the event read may predate it. Without it, only
    a write still pending holds the signal back.

  Returns `:ok` when no action was needed (no linked meeting, already
  up-to-date) or when the status change and its side effects succeeded.
  """
  @spec apply_change(integer(), String.t() | nil, String.t() | nil, signal(), keyword()) ::
          :ok | {:error, term()}
  def apply_change(calendar_integration_id, provider_event_id, uid, signal, opts \\ []) do
    case find_linked_meeting(calendar_integration_id, provider_event_id, uid) do
      {:ok, meeting} ->
        apply_status_change(meeting, status_for(signal), signal, opts[:snapshot_at])

      {:error, :not_found} ->
        :ok
    end
  end

  @doc """
  Applies an external calendar change signal to a meeting already in hand.

  The same work `apply_change/4` does once it has resolved its identifiers,
  for callers that resolved the meeting themselves. A batch reconciling many
  deletions matches them all in one query (see
  `Tymeslot.Meetings.ExternalCalendar.list_meetings_by_calendar_identifiers/3`) rather than
  paying two lookups per event to learn that most of them link to nothing.
  """
  @spec apply_change_to_meeting(Meeting.t(), signal()) :: :ok | {:error, term()}
  def apply_change_to_meeting(%Meeting{} = meeting, signal) do
    apply_status_change(meeting, status_for(signal), signal, nil)
  end

  @doc """
  Applies `:modified` to a meeting whose event a write of Tymeslot's own has
  just left where the host moved it (`Tymeslot.Meetings.CalendarWriteTiming`).
  The write knows the move for the host's, so its job, pending still, does not
  hold the signal back as it does a sync's.
  """
  @spec apply_kept_move(Meeting.t()) :: :ok | {:error, term()}
  def apply_kept_move(%Meeting{} = meeting),
    do: apply_status_change(meeting, :externally_modified, :modified, :own_write)

  @doc """
  Records that `meeting`'s event was deleted, as `apply_change_to_meeting/2`
  does before it cancels the booking, for a caller that can only cancel it once
  its own transaction has committed
  (`Tymeslot.Meetings.ExternalDeletion.cancel_recorded/1`). Answers the
  meeting recorded, or nil when nothing is owed: the deletion does not concern
  the meeting, or was recorded before.
  """
  @spec record_deletion(Meeting.t()) :: Meeting.t() | nil
  def record_deletion(%Meeting{} = meeting) do
    with nil <- disqualified(meeting, :deleted, nil),
         {:ok, %Meeting{} = recorded} <- ExternalDeletion.record(meeting) do
      recorded
    else
      _nothing_owed -> nil
    end
  end

  @doc """
  Tells the host that `meeting`'s event is gone from their calendar while the
  booking stands, for a sync that could not learn whether the event was
  deleted or moved: only the host can say whether the meeting is off.

  The meeting is read again first, since the lookups take time: one
  cancelled, over, or awaiting a new time by now needs no notice. One event
  may be reported missing on every sync for as long as the booking stands, so
  what the host was told is kept on the meeting
  (`CalendarEventMapping.missing_notice/1`) and not told again while nothing
  has changed. The email is queued with that record. When it cannot be, neither
  stands and the reason is returned: a caller that will hear of the event again
  may leave it to the next report, and one deleting the rows that would tell it
  so calls this in that transaction and rolls it back.
  """
  @spec notify_event_missing(Meeting.t()) :: :ok | {:error, term()}
  def notify_event_missing(%Meeting{} = meeting) do
    result =
      Repo.transaction(fn ->
        with {:error, reason} <- queue_missing_notice(meeting), do: Repo.rollback(reason)
      end)

    with {:ok, :ok} <- result, do: :ok
  end

  defp queue_missing_notice(%Meeting{id: meeting_id}) do
    with {:ok, meeting} <- MeetingQueries.get_meeting(meeting_id),
         true <- MeetingState.expects_calendar_event?(meeting),
         false <- ExternalDeletion.slot_elapsed?(meeting),
         notice = CalendarEventMapping.missing_notice(meeting),
         true <- CalendarEventStandingQueries.claim_missing_notice(meeting, notice),
         {:error, _reason} = error <-
           EmailScheduler.schedule_external_booking_change(meeting.id, :deleted) do
      error
    else
      _told_or_nothing_to_tell -> :ok
    end
  end

  @doc """
  Forgets that the host was told `meeting`'s event is missing, now that a sync
  has read it from `provider_calendar_id`, so that they are told should it go
  again. Read from another calendar than the booking's, it may be a guest's
  copy, and says nothing.
  """
  @spec withdraw_missing_notice(Meeting.t(), String.t() | nil) :: :ok
  def withdraw_missing_notice(%Meeting{missing_event_notice: nil}, _provider_calendar_id), do: :ok

  def withdraw_missing_notice(meeting, provider_calendar_id) do
    if UriUtils.uri_safe_match?(meeting.calendar_path, provider_calendar_id),
      do: CalendarEventStandingQueries.clear_missing_notice(meeting),
      else: :ok
  end

  @doc """
  Follows the host's calendar when they lengthened or shortened a meeting
  there without moving its start: the meeting takes the new end.

  The host made the change, so the new end is accepted even where it now
  overlaps another booking. Availability follows at once, and so does the
  meeting's video room; reminders are timed from the start and render the
  meeting as it stands when they are sent, so they follow without a reschedule.
  The booker, or every participant, and every guest are emailed the new end
  with an updated calendar entry, and the host is told who was
  (`Tymeslot.Notifications.Email.EndChangeEmails`).

  An end at or before the start is no length a meeting can have, and one
  that makes it longer than any meeting type may last
  (`Tymeslot.Validation.Constraints.duration_minutes_range/0`) is more likely
  a slip of the host's mouse than a booking to announce; either event is
  treated as an external modification for the host to look at.
  """
  @spec apply_end_change(Meeting.t(), DateTime.t()) :: :ok | {:error, term()}
  def apply_end_change(%Meeting{} = meeting, %DateTime{} = end_time) do
    cond do
      not MeetingState.expects_calendar_event?(meeting) ->
        ignore(meeting, :end_moved, "meeting has no expected calendar event")

      ExternalDeletion.slot_elapsed?(meeting) ->
        ignore(meeting, :end_moved, "meeting slot has already elapsed")

      not DateTime.after?(end_time, meeting.start_time) ->
        apply_change_to_meeting(meeting, :modified)

      DateTime.diff(end_time, meeting.start_time, :minute) > @max_duration_minutes ->
        apply_change_to_meeting(meeting, :modified)

      true ->
        write_end(meeting, end_time)
    end
  end

  defp write_end(meeting, end_time) do
    case MeetingCalendarQueries.update_end_time(meeting, end_time) do
      {:ok, updated} ->
        Logger.info("Meeting end follows the external calendar",
          meeting_id: meeting.id,
          previous_end_time: meeting.end_time,
          end_time: updated.end_time
        )

        resolve_modification(updated)
        Availability.changed(updated.organizer_user_id)
        sync_video_room(updated)
        announce_end(updated)

      # Rescheduled, cancelled, voided or deleted since the event was read:
      # the end was compared against a meeting that no longer stands, so
      # nothing is written and nothing follows from it.
      {:error, :not_found} ->
        Logger.info("External end change dropped: the meeting changed since it was read",
          meeting_id: meeting.id
        )

        :ok
    end
  end

  # Only from a write that landed, so a change that lost its race announces
  # nothing. The notices wait a little and coalesce (see
  # `EmailScheduler.schedule_end_change_emails/1`); chat channels and webhooks
  # are not told, since the booking did not move.
  defp announce_end(meeting) do
    case EmailScheduler.schedule_end_change_emails(meeting) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to schedule the notices of an external end change",
          meeting_id: meeting.id,
          reason: reason
        )

        :ok
    end
  end

  defp sync_video_room(%{video_room_id: nil}), do: :ok
  defp sync_video_room(%{organizer_user_id: nil}), do: :ok

  defp sync_video_room(meeting) do
    case VideoSyncWorker.enqueue(meeting.id, "update") do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to enqueue video room update after an external end change",
          meeting_id: meeting.id,
          reason: reason
        )

        :ok
    end
  end

  @doc """
  Records the end the host's calendar event shows for a meeting at a sync
  that found it in step, as the end a later end change is measured against
  (see `Tymeslot.Integrations.Calendar.TimingChange`). Writes only when it
  differs from the one already recorded; nil (an event with no hours) records
  nothing. A calendar start accepted at the calendar's first read is
  forgotten, since the calendar shows the meeting's own start again.
  """
  @spec record_seen_calendar_end(Meeting.t(), DateTime.t() | nil) :: :ok
  def record_seen_calendar_end(
        %Meeting{accepted_calendar_start_time: %DateTime{}} = meeting,
        end_time
      ),
      do: MeetingCalendarQueries.put_calendar_baseline(meeting.id, nil, end_time)

  def record_seen_calendar_end(_meeting, nil), do: :ok

  def record_seen_calendar_end(%Meeting{seen_calendar_end_time: seen} = meeting, end_time) do
    if seen && DateTime.compare(seen, end_time) == :eq,
      do: :ok,
      else: MeetingCalendarQueries.put_seen_calendar_end(meeting.id, end_time)
  end

  @doc """
  Takes the timing the meeting's calendar event showed when its calendar was
  first read as the starting point later syncs measure it against
  (`Tymeslot.Integrations.Calendar.TimingChange`): `accepted_start`, a start
  other than the meeting's (nil when the event shows the meeting's own), and
  `seen_end`, the end it showed. Nothing about the meeting changes and nobody
  is told: what differs may have changed long ago, while nothing read the
  calendar.

  Skipped when the event read, begun at `snapshot_at`, may predate a
  Tymeslot write to it, so that a time Tymeslot is moving the event away
  from is never accepted; the next sync compares the event afresh.
  """
  @spec accept_calendar_timing(Meeting.t(), DateTime.t() | nil, DateTime.t() | nil, DateTime.t()) ::
          :ok
  def accept_calendar_timing(%Meeting{} = meeting, accepted_start, seen_end, snapshot_at) do
    if own_write_unseen?(meeting, snapshot_at),
      do: ignore(meeting, :first_read, "the event read may predate a Tymeslot calendar write"),
      else: MeetingCalendarQueries.put_calendar_baseline(meeting.id, accepted_start, seen_end)
  end

  @doc """
  Clears a previously recorded external modification, now that the provider
  event agrees with the meeting again.

  The counterpart of the `:modified` signal, and the reason the flag is not
  one-way. Detection is stateless — a sync pass compares one event against one
  meeting and has no memory of what an earlier pass flagged — so nothing else
  in the system ever takes `"externally_modified"` back off a meeting. A
  divergence that resolved itself (the host put the time back, or our own
  write to the provider finally landed) would otherwise leave the host with a
  permanent badge and a notification that was never withdrawn.

  Deliberately narrow: `"externally_deleted"` is left alone. That signal
  auto-cancels the meeting, and the status is the record of why it was
  cancelled, not a condition that can lapse.
  """
  @spec resolve_modification(Meeting.t()) :: :ok
  def resolve_modification(%{calendar_sync_status: :externally_modified} = meeting) do
    MeetingCalendarQueries.clear_external_modification(meeting.id)

    Logger.info("External calendar modification resolved",
      meeting_id: meeting.id
    )

    :ok
  end

  def resolve_modification(_meeting), do: :ok

  @doc """
  Looks up a meeting linked to a calendar event by provider event ID or UID.

  Returns `{:ok, meeting}` if a linked meeting is found, `{:error, :not_found}`
  otherwise. Tries `provider_event_id` first, then matches the event's `uid`
  against the meeting's `calendar_uid`.

  The fallback runs when the first lookup *misses*, not merely when the ID is
  absent: a CalDAV event carries an href in `provider_event_id`, while the
  meeting it mirrors carries no provider event ID at all and is only reachable
  by UID. See `Tymeslot.Meetings.CalendarEventLink`
  for the identity rule this implements.
  """
  @spec find_linked_meeting(integer(), String.t() | nil, String.t() | nil) ::
          {:ok, Meeting.t()} | {:error, :not_found}
  def find_linked_meeting(calendar_integration_id, provider_event_id, uid) do
    with {:error, :not_found} <-
           by_provider_event_id(calendar_integration_id, provider_event_id) do
      by_uid(calendar_integration_id, uid)
    end
  end

  defp by_provider_event_id(_calendar_integration_id, nil), do: {:error, :not_found}

  defp by_provider_event_id(calendar_integration_id, provider_event_id),
    do:
      MeetingCalendarQueries.get_by_provider_event_id(
        calendar_integration_id,
        provider_event_id
      )

  defp by_uid(_calendar_integration_id, nil), do: {:error, :not_found}

  defp by_uid(calendar_integration_id, uid),
    do: MeetingCalendarQueries.get_by_calendar_uid_and_integration(calendar_integration_id, uid)

  @spec status_for(signal()) :: Meeting.calendar_sync_status()
  defp status_for(:deleted), do: :externally_deleted
  defp status_for(:modified), do: :externally_modified

  # Both signals share the same conditional-update shape and differ only in
  # the status literal and what happens on a successful write, so both are
  # guarded uniformly here. Two things disqualify a meeting:
  #
  # A void slot (e.g. a pending reschedule request) has no live provider event
  # to have been deleted or modified externally — otherwise the async-deletion
  # window around a reschedule request could mislabel our own voiding as an
  # external change.
  #
  # An elapsed slot cannot be acted on at all: see
  # `ExternalDeletion.slot_elapsed?/1`.
  @spec apply_status_change(
          Meeting.t(),
          Meeting.calendar_sync_status(),
          signal(),
          DateTime.t() | :own_write | nil
        ) ::
          :ok | {:error, term()}
  defp apply_status_change(meeting, new_status, signal, snapshot_at) do
    case disqualified(meeting, signal, snapshot_at) do
      nil -> update_calendar_sync_status(meeting, new_status, signal)
      reason -> ignore(meeting, signal, reason)
    end
  end

  # Why `signal` does not concern `meeting`, or nil when it does.
  defp disqualified(meeting, signal, snapshot_at) do
    cond do
      not MeetingState.expects_calendar_event?(meeting) ->
        "meeting has no expected calendar event"

      ExternalDeletion.slot_elapsed?(meeting) ->
        "meeting slot has already elapsed"

      # A booking brought back whose new event is still to be written: what the
      # calendar reports gone is the event Tymeslot deleted when it lapsed.
      signal == :deleted and CalendarEventMapping.deleted?(meeting) ->
        "Tymeslot deleted the event itself"

      # Other deletions stay unguarded: a removed event is gone whatever is queued.
      signal == :modified and own_write_unseen?(meeting, snapshot_at) ->
        "the event read may predate a Tymeslot calendar write"

      true ->
        nil
    end
  end

  # Whether the event this signal was derived from may not show Tymeslot's own
  # latest write to it yet, so that comparing it with the meeting would flag
  # Tymeslot's change as the host's. An attendee reschedule moves the booking
  # at once and a CalendarEventWorker job updates the calendar a few seconds
  # later; until then the event still shows the old time, and flagging it
  # would offer the host a move back to that old time, an undo of the
  # attendee's reschedule.
  #
  # A job still pending is the obvious case. The other is a job that finished
  # while the event was being read and processed: a sync reads the event, then
  # pages, refreshes series and writes the cache before it reconciles, and a
  # job completing in that window is no longer pending when asked, yet its
  # write may have landed after the read. So a job that completed at or after
  # the read began counts too. Its write is itself a change the provider
  # reports, so the next pass compares the event afresh.
  #
  # A pending job may be waiting out an outage, for hours, and a move the host
  # makes meanwhile is not flagged here: the job finds it when it writes, and
  # then sees to it (`Tymeslot.Meetings.CalendarWriteTiming`). A create, update
  # or replacement that succeeds drops the creates and updates that were waiting
  # before it, but for an update asked for in the last few minutes, which may
  # carry a later change. So none left over from the outage holds a change of
  # the host's back once the calendar has the booking as it is.
  #
  # The read's start is the only safe anchor. The meeting's `updated_at` moves
  # on unrelated changes, and comparing the event's last-modified time against
  # it would hold back a genuine host move for good once anything else touched
  # the meeting; no column records Tymeslot's last calendar-relevant change.
  defp own_write_unseen?(_meeting, :own_write), do: false

  defp own_write_unseen?(meeting, nil),
    do: Jobs.pending_meeting_job?(CalendarEventWorker, meeting.id)

  defp own_write_unseen?(meeting, %DateTime{} = snapshot_at),
    do: Jobs.meeting_job_since?(CalendarEventWorker, meeting.id, snapshot_at)

  @spec ignore(Meeting.t(), signal() | :end_moved | :first_read, String.t()) :: :ok
  defp ignore(meeting, signal, reason) do
    Logger.debug("Ignoring external calendar signal",
      meeting_id: meeting.id,
      signal: signal,
      status: meeting.status,
      reason: reason
    )

    :ok
  end

  defp update_calendar_sync_status(meeting, new_status, signal) do
    # Use conditional update to prevent duplicate emails/cancellations when
    # the same signal arrives twice (e.g., webhook retry or concurrent
    # reconciliation).
    case record_status(meeting, new_status) do
      {:ok, %{} = updated_meeting} ->
        Logger.info("Calendar sync status updated",
          meeting_id: meeting.id,
          signal: signal,
          new_status: new_status
        )

        act_on(signal, updated_meeting)

      {:ok, unchanged} when unchanged in [:already_set, :moved_on] ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to update calendar sync status",
          meeting_id: meeting.id,
          signal: signal,
          error: reason
        )

        {:error, reason}
    end
  end

  defp record_status(meeting, :externally_deleted), do: ExternalDeletion.record(meeting)

  defp record_status(meeting, status),
    do: MeetingCalendarQueries.update_calendar_sync_status_if_changed(meeting.id, status)

  defp act_on(:deleted, meeting), do: ExternalDeletion.cancel_recorded(meeting)

  defp act_on(:modified, meeting) do
    notify_host(meeting, :modified)
    Telemetry.external_change(:externally_modified)
  end

  # Scheduled rather than sent, so a failed send is retried by the email job.
  # A failed insert is logged by the scheduler and does not undo the change.
  @spec notify_host(Meeting.t(), signal()) :: :ok
  defp notify_host(meeting, signal) do
    _scheduled = EmailScheduler.schedule_external_booking_change(meeting.id, signal)
    :ok
  end
end
