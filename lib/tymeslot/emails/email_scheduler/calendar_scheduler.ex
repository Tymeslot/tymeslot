defmodule Tymeslot.Emails.EmailScheduler.CalendarScheduler do
  @moduledoc """
  Schedules the calendar emails via Oban: invitations and update notices for
  dashboard events, and the host's notices about what their calendar did to
  a booking.
  """

  alias Tymeslot.Clock
  alias Tymeslot.Emails.EmailScheduler.EmailJobQueries
  alias Tymeslot.Emails.EmailScheduler.Helpers
  alias Tymeslot.Emails.Templates.CalendarChangeError
  alias Tymeslot.Emails.Templates.CalendarSyncError
  alias Tymeslot.Workers.EmailWorker

  # How long a notice that the calendar did not take a write stands for the
  # same one again.
  @told_for_days 1

  @doc """
  Schedules a calendar invitation email with high priority.

  Takes a map with atom keys containing event details and the organiser's user ID.
  DateTimes are passed as ISO 8601 strings for JSON serialisation. An all-day
  event passes `all_day: true` with ISO 8601 `event_start_date` and exclusive
  `event_end_date` instead of the two instants, which it does not have.

  `method: :cancel` makes it a cancellation instead, and `series: true` a
  cancellation of every occurrence of a recurring event, and `removed: true`
  the recipient's removal from an event that still takes place.
  `event_recurrence_rule` is the RRULE value of a series invited as a whole.
  `ical_uid` (the attachment's UID, when not `event_uid`) and
  `other_entries` (further entries it changes, as
  `SeriesIdentity.to_arg/1` writes them) say which entries in the guest's
  calendar it changes (`Tymeslot.Meetings.AttendeeNotifications.SeriesIdentity`).
  The job carries all it says, so it does not depend on the event still
  being cached when it runs, except the notes of an Exchange event, which it
  reads from the server where `event_notes` says
  (`Tymeslot.Meetings.AttendeeNotifications.ExchangeNotes.source/1`).

  An email held back until a single event is over is dropped. One about an
  event that is over already as it is scheduled is sent: its organiser asked
  for that.

  Not unique: the callers schedule once per change of an event or of who
  attends it, and a guest added, removed and added again within minutes is
  owed all three emails, the last of which says whether they attend.
  """
  @spec schedule_calendar_invitation(map()) :: :ok | {:error, term()}
  def schedule_calendar_invitation(params) do
    method = Map.get(params, :method, :request)
    sequence = Map.get(params, :sequence)

    %{
      "action" => "send_calendar_invitation",
      "user_id" => params.user_id,
      "attendee_email" => params.attendee_email,
      "event_title" => params.event_title,
      "event_uid" => params.event_uid,
      "ical_uid" => params[:ical_uid],
      "other_entries" => params[:other_entries] || [],
      "event_start_at" => params.event_start_at,
      "event_end_at" => params.event_end_at,
      "event_all_day" => Map.get(params, :all_day, false),
      "event_start_date" => params[:event_start_date],
      "event_end_date" => params[:event_end_date],
      "event_location" => params[:event_location],
      "event_video_link" => params[:event_video_link],
      "event_description" => params[:event_description],
      "event_recurrence_rule" => params[:event_recurrence_rule],
      "method" => Atom.to_string(method),
      "sequence" => sequence,
      "event_series" => Map.get(params, :series, false),
      "event_removed" => Map.get(params, :removed, false),
      "relevant_until" => params |> event_over_at() |> still_ahead() |> Helpers.relevant_until()
    }
    |> Map.merge(notes_source_args(params))
    |> EmailWorker.new(queue: :emails, priority: 0)
    |> Helpers.insert(user_id: params.user_id, event_uid: params.event_uid)
    |> Helpers.ok()
  end

  @doc """
  Schedules an event update notification, sent at once.

  Rapid edits are coalesced before this is called, by the attendee
  notification worker's own debounce
  (`Tymeslot.Meetings.AttendeeNotifications.Dispatcher`), which calls this
  once per change it decided to announce. So the job is neither delayed nor
  unique here: a second debounce, or a uniqueness window that also matched
  completed jobs, swallowed a later edit announced within minutes of the
  first.

  `before_start_date`/`before_end_date` are the ISO 8601 dates of an all-day
  baseline. `before_video_link` is the join link the attendees were last
  sent (`nil` for none). `first_notification: true` marks an event that was never
  notified before, whose `before_*` values are therefore unknown rather than
  empty; the handler states the current details instead of diffing.

  `event`, the event as the update left it (string keys, ISO 8601 values),
  makes the job carry everything it says, like an invitation: the handler
  describes that instead of reading the cached event, which a write to a
  whole series or a move to another calendar drops. Such a job is sent at
  once and never coalesced, since the organiser confirmed that one change;
  `series` (`:following` or `:all`) says how much of a series it changed,
  and is left out for one event. `ical_uid` and `other_entries`
  are as on `schedule_calendar_invitation/1`.

  `event_description` is given for an Exchange event only: its notes, which
  the cached event does not keep.
  """
  @spec schedule_event_update_notification(map()) :: :ok | {:error, term()}
  def schedule_event_update_notification(params) do
    method = Map.get(params, :method, :request)
    sequence = Map.get(params, :sequence)

    %{
      "action" => "send_event_update_notification",
      "user_id" => params.user_id,
      "event_uid" => params.event_uid,
      "ical_uid" => params[:ical_uid],
      "other_entries" => params[:other_entries] || [],
      "integration_id" => params.integration_id,
      "attendee_emails" => params.attendee_emails,
      "before_title" => params.before_title,
      "before_location" => params.before_location,
      "before_description" => params.before_description,
      "before_video_link" => params[:before_video_link],
      "before_start_at" => params.before_start_at && DateTime.to_iso8601(params.before_start_at),
      "before_end_at" => params.before_end_at && DateTime.to_iso8601(params.before_end_at),
      "before_start_date" => params[:before_start_date],
      "before_end_date" => params[:before_end_date],
      "first_notification" => Map.get(params, :first_notification, false),
      "method" => Atom.to_string(method),
      "sequence" => sequence
    }
    |> Map.merge(snapshot_args(params))
    |> Map.merge(description_args(params))
    |> EmailWorker.new(queue: :emails, priority: 1)
    |> Helpers.insert(event_uid: params.event_uid)
    |> Helpers.ok()
  end

  @doc """
  Schedules the host's notice that a booking was changed in their external
  calendar (`discrepancy` is `:deleted` or `:modified`). Unique per meeting
  and discrepancy, so sync runs that see the same change again do not tell the
  host twice: for five minutes when the event was changed, as it may well be
  changed again, and for a week when it is gone. Its loss can be reported by
  several feeds, and each report be looked into for days before it is given up.
  That an event stays gone for longer is no news either, which the meeting
  remembers (`Tymeslot.Meetings.ExternalCalendar.notify_event_missing/1`).
  """
  @spec schedule_external_booking_change(term(), :deleted | :modified) :: :ok | {:error, term()}
  def schedule_external_booking_change(meeting_id, discrepancy)
      when discrepancy in [:deleted, :modified] do
    %{
      "action" => "send_external_booking_change",
      "meeting_id" => meeting_id,
      "discrepancy" => Atom.to_string(discrepancy)
    }
    |> EmailWorker.new(
      queue: :emails,
      priority: 1,
      unique: [
        period: external_change_unique_period(discrepancy),
        fields: [:args, :queue],
        keys: [:action, :meeting_id, :discrepancy]
      ]
    )
    |> Helpers.insert(meeting_id: meeting_id, discrepancy: discrepancy)
    |> Helpers.ok()
  end

  # A week is as long as finished jobs are kept (the pruner's `max_age` in
  # `config/runtime.exs`), so a longer period would not hold.
  defp external_change_unique_period(:deleted), do: {7, :days}
  defp external_change_unique_period(:modified), do: 300

  @doc """
  Schedules the owner's notice that a booking's calendar event could not be
  written, or that a `change` to it could not: `:create`, `:update`, `:delete`
  or `:replaced`. The job carries `error_reason` in its stored form
  (`CalendarSyncError.storable_reason/1`), since an arbitrary term does not
  survive the job's JSON args and a provider's error can quote credentials or
  addresses that have no place in `oban_jobs`.

  Unique for a day per meeting, for what the owner is asked to do by hand and
  the time it is about (`to_do`), and for the booking's revision
  (`ical_sequence`), which tells a booking moved away and back from one never
  moved. A late video link is a revision too, though it moves nothing, so the
  revision it made is taken for the one before (`told_before_link?/2`).
  Several writes of one booking can fail for the same reason (its create, then
  the update adding its video link), and each would ask for the event the owner
  was already told to enter; a later move, or a cancellation, asks for
  something else.
  """
  @spec schedule_calendar_sync_error(map(), :create | CalendarChangeError.change(), term()) ::
          :ok | {:error, term()}
  def schedule_calendar_sync_error(meeting, change, error_reason)
      when change in [:create, :update, :delete, :replaced] do
    request = %{
      "action" => "send_calendar_sync_error",
      "meeting_id" => meeting.id,
      "to_do" => by_hand(meeting, change),
      "revision" => meeting.ical_sequence
    }

    if told_before_link?(request, meeting) do
      :ok
    else
      request
      |> Map.put("change", Atom.to_string(change))
      |> Map.put("error_reason", CalendarSyncError.storable_reason(error_reason))
      |> EmailWorker.new(
        queue: :emails,
        priority: 1,
        unique: [
          period: {@told_for_days, :day},
          fields: [:args, :queue],
          keys: [:action, :meeting_id, :to_do, :revision]
        ]
      )
      |> Helpers.insert(meeting_id: meeting.id)
      |> Helpers.ok()
    end
  end

  # Whether the owner was asked the same at the revision before, and the video
  # room has come since: its link then made this one
  # (`Tymeslot.Meetings.VideoRoomAttachment`). A move there and back is two
  # revisions, and a booking put in another place has no room until later.
  defp told_before_link?(request, %{video_room_created_at: %DateTime{} = link_made_at}) do
    now = Clock.utc_now()

    request
    |> Map.update!("revision", &(&1 - 1))
    |> EmailJobQueries.queued_between?(
      DateTime.add(now, -@told_for_days, :day),
      # Stored to the second, which it may have begun after the notice.
      DateTime.add(link_made_at, 1, :second)
    )
  end

  defp told_before_link?(_request, _meeting), do: false

  defp by_hand(meeting, change) do
    Enum.join(
      [
        task(change),
        DateTime.to_iso8601(meeting.start_time),
        DateTime.to_iso8601(meeting.end_time)
      ],
      " "
    )
  end

  defp task(:delete), do: "remove"
  defp task(:replaced), do: "remove old"
  defp task(_create_or_update), do: "enter"

  # When the last of what the email is about is over; `nil` for a series, or an
  # email that changes other entries as well, whose end is not known here.
  defp event_over_at(%{series: true}), do: nil
  defp event_over_at(%{event_recurrence_rule: rule}) when is_binary(rule), do: nil
  defp event_over_at(%{other_entries: [_entry | _rest]}), do: nil

  # The end date is exclusive, and the last place on earth to reach it does so
  # twelve hours after UTC.
  defp event_over_at(%{all_day: true, event_end_date: end_date}) when is_binary(end_date) do
    case Date.from_iso8601(end_date) do
      {:ok, date} -> DateTime.new!(date, ~T[12:00:00])
      {:error, _reason} -> nil
    end
  end

  defp event_over_at(%{event_end_at: end_at}) when is_binary(end_at) do
    case DateTime.from_iso8601(end_at) do
      {:ok, moment, _offset} -> moment
      {:error, _reason} -> nil
    end
  end

  defp event_over_at(_params), do: nil

  defp still_ahead(nil), do: nil

  defp still_ahead(moment),
    do: if(DateTime.after?(moment, Clock.utc_now()), do: moment, else: nil)

  defp snapshot_args(%{event: %{} = event, series: series}) when series in [:following, :all],
    do: %{"event" => event, "series" => Atom.to_string(series)}

  defp snapshot_args(%{event: %{} = event}), do: %{"event" => event}

  defp snapshot_args(_params), do: %{}

  defp notes_source_args(%{event_notes: %{} = source}), do: %{"event_notes" => source}
  defp notes_source_args(_params), do: %{}

  defp description_args(%{event_description: notes}), do: %{"event_description" => notes}
  defp description_args(_params), do: %{}
end
