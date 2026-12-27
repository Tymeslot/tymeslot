defmodule Tymeslot.Integrations.Calendar.CalDAV.QueuedBooking do
  @moduledoc """
  The booking behind a change queued for a CalDAV server
  (`Tymeslot.Integrations.Calendar.CalDAV.OfflineQueue`): which one it is,
  where its event has got to, and what replaying the deletion of its event does
  to it.

  A host who deletes a booking's calendar copy cancels the booking. When the
  server could not be reached, the booking stands until the replay has deleted
  the event, and is then cancelled as it would have been at once
  (`Tymeslot.Meetings.ExternalCalendar.record_deletion/1`). Only a delete queued
  as such cancels one (`sync_cancels_booking`): the queue also holds deletes
  Tymeslot made itself, and a booking given a new time since the host deleted its
  event stands (`QueueWiring.withdraw_cancellation/1`).
  """

  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.Integrations.Calendar.CalDAV.Base, as: CalDAVBase
  alias Tymeslot.Integrations.Calendar.CalDAV.Events
  alias Tymeslot.Integrations.Calendar.CalDAV.QueueQueries
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.MovedEvent
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.Providers.CaldavCommon
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Meetings.CalendarWriteTiming
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Meetings.PackageDates
  alias Tymeslot.Repo

  @type row :: ProviderCalendarEventSchema.t()

  @doc "The meeting that still expects its calendar event and claims `row`, or nil."
  @spec claiming(row()) :: MeetingSchema.t() | nil
  def claiming(%ProviderCalendarEventSchema{} = row) do
    row.calendar_integration_id
    |> ExternalCalendar.list_meetings_by_calendar_identifiers(
      ExternalCalendar.calendar_event_identifiers(row)
    )
    |> Map.values()
    |> Enum.find(&MeetingState.expects_calendar_event?/1)
  end

  @doc """
  Where the event of `meeting` is, once the server has none at its address:
  `:gone`, or in another calendar of the account (`MovedEvent.locate/1`).
  """
  @spec whereabouts(MeetingSchema.t()) ::
          :gone | {:document, CalendarEvent.t(), String.t()} | {:error, term()}
  def whereabouts(meeting) do
    case locate(meeting) do
      # Only a copy that may be somebody else's was found.
      {:unclaimed, _event} -> {:error, :event_search_refused}
      answer -> answer
    end
  end

  defp locate(meeting) do
    # An event Tymeslot deleted itself needs no search.
    if CalendarEventMapping.deleted?(meeting) do
      :gone
    else
      case MovedEvent.locate(meeting) do
        :gone -> :gone
        {:document, _event, _calendar_id} = found -> found
        {:unclaimed, _event} = found -> found
        {:error, :out_of_time} -> {:error, :timeout}
        {:error, _reason} = error -> error
        # What only the other providers answer, which have no queue.
        _not_caldav -> {:error, :event_search_refused}
      end
    end
  end

  @doc """
  `event_data`, a queued change about to be written to the event of `row` in
  `path`, with the time it is to carry: the host may have moved the event while
  the change waited (`Tymeslot.Meetings.CalendarWriteTiming`). `read` is what
  reading the event answered, where it has been read already. With it comes what
  is to be called once the change is written.

  Only a change that carries the booking's own time is judged. Any other was made
  to the event itself, in the calendar grid.
  """
  @spec timed(row(), CalDAVBase.client(), String.t(), map(), {:ok, [CalendarEvent.t()]} | nil) ::
          {:ok, map(), (-> :ok)} | {:error, term()}
  def timed(%ProviderCalendarEventSchema{} = row, client, path, event_data, read \\ nil) do
    meeting = claiming(row)

    if meeting != nil and booked_time?(meeting, row) do
      read = read || read_event(row, client, path)

      with {:ok, event_data, outcome} <-
             CalendarWriteTiming.settle_read(meeting, event_data, read),
           do:
             {:ok, event_data,
              fn -> CalendarWriteTiming.written(meeting, event_data, outcome) end}
    else
      {:ok, event_data, fn -> :ok end}
    end
  end

  defp booked_time?(meeting, %{start_at: %DateTime{} = start_at, end_at: %DateTime{} = end_at}),
    do:
      DateTime.compare(meeting.start_time, DateTime.truncate(start_at, :second)) == :eq and
        DateTime.compare(meeting.end_time, DateTime.truncate(end_at, :second)) == :eq

  defp booked_time?(_meeting, _all_day), do: false

  defp read_event(row, client, path) do
    client
    |> Map.put(:calendar_paths, [path])
    |> CaldavCommon.fetch_event(%{
      uid: row.uid,
      provider_event_id: row.provider_event_id,
      calendar_integration_id: row.calendar_integration_id
    })
  end

  @doc """
  Deletes the event of the queued delete `row`, addressed in `path` with
  `opts`, and cancels the booking it was the copy of when that is what the host
  asked for.

  A booking is cancelled only once its event is off the calendar: one the server
  has nothing for is looked for in the account's other calendars, and deleted
  where the host moved it, unless that calendar may be another person's
  (`MovedEvent.deletable/2`). A date of a package somebody has booked, or is
  booking, since the delete was queued is refused as it is in the calendar grid
  (`PackageDates.check_can_cancel/2`), with nothing sent.

  A deletion that could not be recorded on the booking is an error, though the
  event is gone: `row` is all that says the booking is to be cancelled, so it
  has to be replayed, and then finds no event. Once recorded, a cancellation that
  fails is not one: it is tried again later
  (`Tymeslot.Meetings.ExternalDeletion`).
  Makes requests and announces the cancellation, so never to be called inside a
  transaction.
  """
  @spec delete(row(), CalDAVBase.client(), String.t(), keyword()) ::
          :ok | {:refused, PackageDates.cancel_refusal()} | {:error, term()}
  def delete(%ProviderCalendarEventSchema{sync_cancels_booking: true} = row, client, path, opts) do
    case claiming(row) do
      nil -> delete_event(row, client, path, opts)
      meeting -> delete_booked(row, meeting, client, path, opts)
    end
  end

  def delete(%ProviderCalendarEventSchema{} = row, client, path, opts),
    do: delete_event(row, client, path, opts)

  # Already gone counts as deleted. This is only a safe reading because the
  # queue addresses the collection the event was written to, and an href, when
  # the row has one, overrides it: the same 404 against a URL guessed from the
  # wrong collection would report a delete that never happened.
  defp delete_event(row, client, path, opts),
    do: Events.delete_calendar_event(client, path, row.uid, opts)

  defp delete_booked(row, meeting, client, path, opts) do
    with :ok <- check_cancellable(meeting),
         :ok <- delete_wherever(row, meeting, client, path, opts) do
      cancel(row, meeting)
    end
  end

  defp check_cancellable(meeting) do
    with {:error, refusal} <- PackageDates.check_can_cancel(meeting), do: {:refused, refusal}
  end

  defp delete_wherever(row, meeting, client, path, opts) do
    with {:error, :not_found} <-
           delete_event(row, client, path, Keyword.put(opts, :missing, :error)),
         %CalendarEvent{} = event <- found(meeting),
         :ok <- MovedEvent.deletable(meeting, event) do
      moved_opts = Keyword.put(opts, :provider_event_id, event.provider_event_id)
      delete_event(row, client, event.provider_calendar_id, moved_opts)
    else
      :gone -> :ok
      :unproven -> {:error, :event_search_refused}
      {:error, :out_of_time} -> {:error, :timeout}
      deleted_or_failed -> deleted_or_failed
    end
  end

  defp found(meeting) do
    case locate(meeting) do
      {:document, event, _calendar_id} -> event
      {:unclaimed, event} -> event
      answer -> answer
    end
  end

  defp cancel(row, meeting) do
    with {:ok, recorded} <- record_deletion(row, meeting) do
      if recorded, do: ExternalCalendar.cancel_recorded_deletion(recorded)
      :ok
    end
  end

  # The delete took a while, in which the booking may have been moved. A move
  # withdraws the cancellation under the lock taken here, so it has either done
  # so by now, or it follows and leaves the recorded deletion owing nothing
  # (`Tymeslot.Meetings.ExternalDeletion.resume/2`).
  defp record_deletion(row, meeting) do
    Repo.transaction(fn ->
      with {:ok, current} <- MeetingQueries.get_meeting_for_update(meeting.id),
           true <- QueueQueries.cancels_booking?(row) do
        ExternalCalendar.record_deletion(current)
      else
        _moved_or_gone -> nil
      end
    end)
  rescue
    error ->
      ErrorTracking.report_error(error, __STACKTRACE__, %{
        calendar_integration_id: row.calendar_integration_id,
        uid: row.uid
      })

      {:error, :cancellation_not_recorded}
  end
end
