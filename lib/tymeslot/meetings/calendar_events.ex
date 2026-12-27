defmodule Tymeslot.Meetings.CalendarEvents do
  @moduledoc """
  Queues the deletion of a meeting's calendar event, in the transaction that
  ends the meeting or takes the event off it. An error is for that
  transaction to roll back.
  """

  alias Tymeslot.Integrations.Calendar.CalendarEventScheduler
  alias Tymeslot.Meetings.CalendarEventMapping

  @doc "Queues the deletion of the calendar event of a meeting that keeps naming it."
  @spec cancel_calendar_event(Ecto.Schema.t()) :: :ok | {:error, term()}
  def cancel_calendar_event(meeting) do
    with {:ok, _job} <- CalendarEventScheduler.schedule_calendar_deletion(meeting.id), do: :ok
  end

  @doc """
  Queues the deletion of the calendar event of a meeting that is about to
  stop carrying it.

  Pass the meeting as it was *before* its event mapping was cleared: the
  event's identifiers are copied into the job, since the meeting will not name
  it when the job runs. The job is a replacement of an event the meeting no
  longer carries, which only deletes it
  (`Tymeslot.Meetings.CalendarEventReplacement.replace/3`), whatever the meeting has
  become by then; its calendar is the one the meeting still names. A meeting
  with no calendar integration has no event to delete.
  """
  @spec release_calendar_event(Ecto.Schema.t()) :: :ok | {:error, term()}
  def release_calendar_event(%{calendar_integration_id: nil}), do: :ok

  def release_calendar_event(meeting) do
    with event_id when is_binary(event_id) <- CalendarEventMapping.event_identifier(meeting),
         {:ok, _job} <-
           CalendarEventScheduler.schedule_calendar_replacement(
             meeting.id,
             event_id,
             meeting.provider_event_ical_uid
           ) do
      :ok
    else
      nil -> :ok
      {:error, _reason} = error -> error
    end
  end
end
