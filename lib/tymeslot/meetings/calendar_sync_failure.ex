defmodule Tymeslot.Meetings.CalendarSyncFailure do
  @moduledoc """
  Tells a meeting's owner that its calendar event could not be written and
  needs their attention, for the failures `Tymeslot.Meetings.CalendarEventSync`
  and `Tymeslot.Meetings.CalendarChangeFailure` report.

  The operator is alerted here, where the failure is known, with the reason
  as it is; the owner's email goes out from a job, so a failed send is
  retried, and the alert is not repeated with it. A failure the owner caused
  and only they can undo raises no alert: there is nothing for an operator
  to do about it.
  """

  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Emails.Templates.CalendarSyncError
  alias Tymeslot.Infrastructure.AdminAlerts
  alias Tymeslot.Infrastructure.Logging.LogFormat

  require Logger

  # The calendar the meeting was booked into left its integration's list:
  # it was deleted, or its share or delegation was withdrawn. Deselecting a
  # calendar keeps it listed, so that alone never reaches this reason.
  # `:login_refused` is a password calendar's server refusing the stored login
  # through every attempt: changed there, or its sign-in is down.
  # `:access_refused` is a connection that lost its access and still waits to be
  # reconnected, and `:former_calendar_refused` a calendar the owner no longer
  # books into refusing a write for want of access. `:event_calendar_not_ours` is
  # an event left alone because its calendar may be another person's.
  @owner_only [
    :booking_calendar_unavailable,
    :login_refused,
    :access_refused,
    :former_calendar_refused,
    :event_calendar_not_ours
  ]

  @doc """
  Schedules the owner's email for `meeting`, saying why in `error_reason`
  (see `CalendarSyncError.storable_reason/1`), and raises the operator alert
  unless the owner alone can act on the reason (see the moduledoc). `change`
  is what the calendar did not take: the new event, a change to it, or the
  removal of the one it replaced.
  """
  @spec notify_owner(map(), term(), :create | :update | :delete | :replaced) ::
          :ok | {:error, term()}
  def notify_owner(meeting, error_reason, change \\ :create) do
    Logger.info("Scheduling calendar sync error notification to owner",
      meeting_id: meeting.id,
      change: change,
      error: LogFormat.reason(error_reason)
    )

    if error_reason not in @owner_only, do: alert_operator(meeting, error_reason)

    EmailScheduler.schedule_calendar_sync_error(meeting, change, error_reason)
  end

  defp alert_operator(meeting, error_reason) do
    AdminAlerts.report(:calendar_sync_error,
      summary: "Calendar sync failed for meeting",
      reason: error_reason,
      context: %{
        meeting_id: meeting.id,
        owner_email: CalendarSyncError.recipient_email(meeting),
        calendar_integration_id: Map.get(meeting, :calendar_integration_id)
      }
    )
  end
end
