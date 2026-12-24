defmodule Tymeslot.CalendarGrid.BookingCopy do
  @moduledoc """
  Deleting the calendar copy of a Tymeslot booking: the provider delete, and
  the cancellation of the booking it was the copy of.

  Only a meeting that still expects its calendar event is cancelled by the
  delete; the copy of a cancelled, declined, expired or voided one is a plain
  event. The provider delete itself, and what a `:not_found` answer means,
  stay with `Tymeslot.Integrations.Calendar.Events.delete_confirmed/3`.
  """

  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.Integrations.Calendar.Events, as: CalendarEvents
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Meetings.PackageDates

  @doc """
  Deletes an event on the provider, then reconciles any Tymeslot meeting
  linked to it as externally deleted.

  The linked meeting is looked up before the delete, so its attendee email
  can still be reported once the reconciliation has cancelled it. Nothing is
  reconciled when the delete fails.

  An event the account no longer has is not a failed delete (see
  `Tymeslot.Integrations.Calendar.Events.delete_confirmed/3`): its booking is
  reconciled exactly as a successful delete's would be, the result marked
  `already_gone: true`.

  Returns `{:ok, result}` where `result` carries `:uid`, `:integration_id`,
  `:reconcile_result` and, when a meeting was linked, `:meeting_attendee_email`.
  A delete of one occurrence (the `occurrence:` option of
  `Tymeslot.Integrations.Calendar.Events.delete_event/3`) also carries
  `:document`, the document the rest of the series now lives in.

  An `{:error, _}` return means the provider refused the delete and the event
  is still on the calendar. A reconciliation that fails once the event is
  gone is not that: it is reported in `:reconcile_result`, whether it came
  back as an error or blew up, so callers can tell the organiser their
  booking may still stand rather than that the delete failed.
  """
  @spec delete_event_and_reconcile(
          String.t(),
          String.t() | nil,
          {pos_integer(), pos_integer()},
          keyword()
        ) :: {:ok, map()} | {:error, term()}
  def delete_event_and_reconcile(
        uid,
        provider_event_id,
        {integration_id, _user_id} = context,
        opts
      ) do
    linked_meeting = live_linked_meeting(integration_id, provider_event_id, uid)

    with {:ok, deleted} <- CalendarEvents.delete_confirmed(uid, context, opts) do
      reconcile_result = reconcile_deleted(integration_id, provider_event_id, uid)

      result =
        Map.merge(deleted, %{
          uid: uid,
          integration_id: integration_id,
          reconcile_result: reconcile_result
        })

      case linked_meeting do
        {:ok, meeting} -> {:ok, Map.put(result, :meeting_attendee_email, meeting.attendee_email)}
        {:error, :not_found} -> {:ok, result}
      end
    end
  end

  @doc """
  Refuses deleting `event` when it is the calendar copy of a date the host
  may not cancel: one of a package somebody is booked on
  (`Tymeslot.Meetings.PackageDates.check_can_cancel/2`). Asked before the
  provider delete, since a date whose event is gone is cancelled whoever is
  booked. Any other event may go.
  """
  @spec check_deletable(map()) :: :ok | {:error, PackageDates.cancel_refusal()}
  def check_deletable(event) do
    case live_linked_meeting(
           event.calendar_integration_id,
           Map.get(event, :provider_event_id),
           event.uid
         ) do
      {:ok, meeting} -> PackageDates.check_can_cancel(meeting)
      {:error, :not_found} -> :ok
    end
  end

  defp live_linked_meeting(integration_id, provider_event_id, uid) do
    with {:ok, meeting} <- Sync.find_meeting(integration_id, provider_event_id, uid) do
      if MeetingState.expects_calendar_event?(meeting),
        do: {:ok, meeting},
        else: {:error, :not_found}
    end
  end

  # The event is already off the calendar by the time this runs, so a raise
  # here must not escape as a failed delete: the caller would report an event
  # that no longer exists as still needing deleting, and say nothing about the
  # booking that was left standing. Reported as a failed reconciliation
  # instead, which is what it is.
  defp reconcile_deleted(integration_id, provider_event_id, uid) do
    Sync.reconcile(integration_id, provider_event_id, uid, :deleted)
  rescue
    error ->
      ErrorTracking.report_error(error, __STACKTRACE__, %{
        calendar_integration_id: integration_id,
        provider_event_id: provider_event_id
      })

      {:error, error}
  end
end
