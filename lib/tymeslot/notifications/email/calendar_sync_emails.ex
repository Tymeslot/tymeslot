defmodule Tymeslot.Notifications.Email.CalendarSyncEmails do
  @moduledoc """
  The emails telling a host what their calendar did to a booking: that the
  booking was moved there, outside Tymeslot, that its event is gone while the
  booking stands, or that its calendar event could not be written, moved or
  removed.

  All are raised by calendar sync code, which only schedules them
  (`Tymeslot.Emails.EmailScheduler.schedule_external_booking_change/2`,
  `schedule_calendar_sync_error/3`); these handlers send them from the email
  job, so a failed send is retried rather than lost.
  """

  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Meetings.CalendarChangeFailure
  alias Tymeslot.Notifications.Email.Handler
  alias Tymeslot.Notifications.Email.MeetingEmails

  @behaviour Handler

  # The stored form of `Tymeslot.Emails.Templates.ExternalBookingChange.discrepancy()`,
  # mapped back explicitly rather than with `String.to_existing_atom/1`, so a
  # job can only ever carry one of the two.
  @discrepancies %{"deleted" => :deleted, "modified" => :modified}

  @changes %{"update" => :update, "delete" => :delete, "replaced" => :replaced}
  @change_overtaken "The calendar no longer needs changing"

  # An unknown discrepancy is a fault (nothing schedules one), and a missing
  # meeting is `MeetingEmails`' to answer.
  @impl Handler
  def expected_discard?(reason), do: reason == @change_overtaken

  @doc """
  Tells the host that a booking was changed in their external calendar.
  """
  @spec handle_external_booking_change(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_external_booking_change(%{"meeting_id" => meeting_id, "discrepancy" => stored}) do
    case Map.fetch(@discrepancies, stored) do
      {:ok, discrepancy} ->
        MeetingEmails.with_meeting(meeting_id, "external booking change", fn meeting ->
          meeting
          |> Config.email_service_module().send_external_booking_change(
            meeting.organizer_email,
            discrepancy
          )
          |> sent()
        end)

      :error ->
        {:discard, "Unknown discrepancy: #{inspect(stored)}"}
    end
  end

  @doc """
  Tells the calendar's owner that a booking's calendar event could not be
  written, or, with a `"change"` of `"update"`, `"delete"` or `"replaced"`,
  that one already there could not be changed or removed. Dropped once there is nothing left to do
  by hand (`CalendarChangeFailure.outstanding?/2`): the booking was cancelled
  while the email waited, say. `"error_reason"` is the failure as the email
  states it.
  """
  @spec handle_calendar_sync_error(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_calendar_sync_error(
        %{"meeting_id" => meeting_id, "error_reason" => error_reason} = args
      ) do
    MeetingEmails.with_meeting(meeting_id, "calendar sync error", fn meeting ->
      change = Map.get(@changes, args["change"], :create)

      if CalendarChangeFailure.outstanding?(meeting, change),
        do: meeting |> send_sync_error(change, error_reason) |> sent(),
        else: {:discard, @change_overtaken}
    end)
  end

  defp send_sync_error(meeting, :create, error_reason),
    do: Config.email_service_module().send_calendar_sync_error(meeting, error_reason)

  defp send_sync_error(meeting, change, error_reason),
    do: Config.email_service_module().send_calendar_change_error(meeting, change, error_reason)

  defp sent({:ok, _result}), do: :ok
  defp sent({:error, _reason} = error), do: error
end
