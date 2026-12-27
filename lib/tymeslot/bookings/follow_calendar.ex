defmodule Tymeslot.Bookings.FollowCalendar do
  @moduledoc """
  Moves a booking to the time its calendar event now has, after the host
  moved the event in their own calendar. `Tymeslot.Meetings.CalendarMove`
  decides when the host is offered that.

  What follows the move is what follows a reschedule: availability, the
  provider's video room, reminders re-pinned to the new time, the reschedule
  emails to the attendee, the organiser and the guests, and the webhook,
  Telegram and Slack dispatches. What `Tymeslot.Bookings.Reschedule` checks
  before it moves a booking is left out, because only Tymeslot choosing the
  time needs it: the host picked this time in their calendar, so no policy,
  availability, calendar or conflict check second-guesses it, no approval
  gate applies and the location stays. The calendar already holds the time,
  so nothing is written back to it; a write-back would only echo the event
  onto itself.

  The duration follows the event's length, and the event's end becomes the
  one a later end change in the calendar is measured against
  (`seen_calendar_end_time`), as when the meeting follows an end change
  (`Tymeslot.Meetings.ExternalCalendarChanges.apply_end_change/2`).
  """

  require Logger

  alias Ecto.Changeset
  alias Tymeslot.Availability
  alias Tymeslot.Bookings.MoveEffects
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Meetings.GuestQueries
  alias Tymeslot.Meetings.MeetingCalendarQueries
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.VideoRoomJoinUrls
  alias Tymeslot.Notifications.Orchestrator
  alias Tymeslot.Repo

  # The organiser's copy of the reschedule emails says the host moved the
  # meeting rather than naming the attendee, and the chat messages that it was
  # moved in their calendar.
  @reschedule_opts [moved_by: :host, acted_by: :calendar]

  @doc """
  Moves `meeting` to `start_time`–`end_time`. The caller decides whether the
  meeting is eligible; this checks nothing of its own.

  The caller's decision was made on the row as it was read, and a confirm
  from a second tab or an attendee's reschedule may commit before the lock
  is taken. `:guard`, a function of the locked row returning `:ok` or
  `{:error, reason}`, re-runs that decision under the lock, and a refusal
  comes back as `{:error, reason}` with nothing written or sent.

  `{:error, :slot_taken}` means another confirmed booking of the organiser's
  already starts at `start_time`; any other failure to write is
  `{:error, :failed_to_update_meeting}`.
  """
  @spec execute(MeetingSchema.t(), DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, MeetingSchema.t()} | {:error, term()}
  def execute(
        %MeetingSchema{} = meeting,
        %DateTime{} = start_time,
        %DateTime{} = end_time,
        opts \\ []
      ) do
    guard = Keyword.get(opts, :guard, fn _current -> :ok end)

    case Repo.transaction(fn -> write(meeting, start_time, end_time, guard) end) do
      {:ok, updated} ->
        Availability.changed(updated.organizer_user_id)
        {:ok, updated}

      {:error, {:refused, reason}} ->
        {:error, reason}

      {:error, %Changeset{} = changeset} = error ->
        if slot_taken?(changeset), do: {:error, :slot_taken}, else: failed(meeting, error)

      error ->
        failed(meeting, error)
    end
  end

  defp failed(meeting, {:error, reason}) do
    Logger.warning("Failed to move the meeting to its calendar event's time",
      meeting_id: meeting.id,
      reason: LogFormat.reason(reason)
    )

    {:error, :failed_to_update_meeting}
  end

  # The unique index on a confirmed booking's start time
  # (`MeetingSchema`'s `unique_confirmed_meeting_per_organizer_at_time`).
  defp slot_taken?(%Changeset{errors: errors}) do
    Enum.any?(errors, fn {_field, {_message, meta}} ->
      meta[:constraint] == :unique and
        meta[:constraint_name] == "unique_confirmed_meeting_per_organizer_at_time"
    end)
  end

  # Written as `Reschedule` writes a new time, less its conflict check: under
  # the row's lock, with the calendar revision moved on from the row as it
  # stands, and with everything the move owes queued in the same transaction,
  # so it commits with the new time or not at all.
  defp write(meeting, start_time, end_time, guard) do
    with {:ok, current} <- MeetingQueries.get_meeting_for_update(meeting.id),
         :ok <- refuse_unless(guard.(current)),
         {:ok, updated} <-
           MeetingQueries.update_meeting(current, attrs(current, start_time, end_time)),
         :ok <- repin_reminders(updated),
         :ok <- MoveEffects.sync_provider_room(updated),
         :ok <- MoveEffects.announce(updated, current, @reschedule_opts) do
      :ok = MeetingCalendarQueries.put_seen_calendar_end(updated.id, updated.end_time)
      # As in `Reschedule`: everyone is told the new times, and the guests
      # answer again for the new one.
      :ok = MeetingCalendarQueries.clear_notified_ends(updated.id)
      _reset = GuestQueries.reset_for_new_time(updated.id)
      updated
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp refuse_unless(:ok), do: :ok
  defp refuse_unless({:error, reason}), do: {:error, {:refused, reason}}

  # Reminders already sent were pinned to the old time, so their tracking is
  # reset and they cannot suppress the new ones. Join links that expire
  # relative to the meeting time are rebuilt for the new one before the
  # write, since the emails are rendered from the row it returns. The
  # external-change flag, and the host's dismissal of it, described the
  # difference the move removes. The move is announced afresh, so whether the
  # last announcement carried a join link no longer matters.
  defp attrs(current, start_time, end_time) do
    Map.merge(
      %{
        start_time: start_time,
        end_time: end_time,
        duration: DateTime.diff(end_time, start_time, :minute),
        reminders_sent: [],
        reminder_email_sent: false,
        ical_sequence: current.ical_sequence + 1,
        calendar_sync_status: nil,
        calendar_sync_status_dismissed_at: nil,
        announced_without_link_at: nil
      },
      VideoRoomJoinUrls.refreshed_join_url_attrs(current, start_time)
    )
  end

  defp repin_reminders(meeting) do
    case Orchestrator.schedule_reminder_notifications(meeting, replace: true) do
      :ok -> :ok
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, {:reminders_not_settled, reason}}
    end
  rescue
    exception -> {:error, {:reminders_not_settled, exception}}
  end
end
