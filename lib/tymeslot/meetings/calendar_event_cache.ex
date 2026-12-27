defmodule Tymeslot.Meetings.CalendarEventCache do
  @moduledoc """
  Keeps the local cache of provider calendar events (`provider_calendar_event`)
  in step with the writes `Tymeslot.Meetings.CalendarEventSync` makes to a
  meeting's event, rather than waiting for the next inbound sync to notice.
  """

  alias Tymeslot.Availability
  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalDAV.QueueQueries
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Integrations.Calendar.Google.ConferenceData
  alias Tymeslot.Integrations.Calendar.IntegrationCacheQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.SyncBroadcast
  alias Tymeslot.Integrations.Calendar.SyncSchedule
  alias Tymeslot.Meetings.CalendarEventLink
  alias Tymeslot.Repo
  require Logger

  @doc """
  Writes an outbound update of `meeting`'s event, already pushed to the
  provider as `event_data`, through to the local cache.

  Always returns `:ok`; see the comment below.
  """
  # Keeps the cache row (and any live calendar-grid viewers subscribed via
  # PubSub) in sync with a Tymeslot-initiated change, instead of waiting on
  # the next inbound sync cycle to notice the drift.
  #
  # The inbound counterpart is
  # `Tymeslot.Integrations.Calendar.Sync.post_commit_reconciliation/2`, and the
  # availability-cache invalidation is here for the reason it is there, in the
  # same order: Exchange answers availability out of this very table
  # (`Exchange.Provider.list_events/2` is a cache read), so a row this function
  # moves has to drop the slots that were computed from where it used to be
  # before anyone reacts to the broadcast.
  #
  # Never fails the update, and that has to hold for a raise as much as for an
  # error tuple: the provider push has already landed, so letting an exception
  # out would have the worker retry a write that succeeded. The next inbound
  # sync reconciles the row either way.
  @spec write_through_update(map(), map()) :: :ok
  def write_through_update(meeting, event_data) do
    with {:ok, cached_event} <- find_cached_event(meeting),
         {:ok, _updated} <- update_cached_event(cached_event, event_data) do
      if frees_time?(cached_event, event_data), do: free_old_time(meeting)
      Availability.changed(meeting.organizer_user_id)
      SyncBroadcast.broadcast_cache_update(meeting.organizer_user_id, [cached_event.uid])
    else
      {:error, :not_found} ->
        # No cache row yet — e.g. this is the very first outbound push and no
        # inbound sync has cached the event. Nothing stale to correct, but an
        # Exchange calendar that is not shown blocks without caching any event.
        free_old_time(meeting)
        Availability.changed(meeting.organizer_user_id)

      {:error, reason} ->
        log_write_through_failure(meeting, reason)
    end
  rescue
    error ->
      ErrorTracking.report_error(error, __STACKTRACE__, %{meeting_id: meeting.id})
  end

  @doc """
  Caches the event just written for `meeting` as `event_data`, when its
  calendar is a CalDAV one. Does nothing for any other provider.

  A CalDAV sync recognises a deleted event by its cached row: a delta names
  only the address of what has gone, and a listing leaves it out. Without a row
  an event its host deletes before the first sync goes unnoticed, and the
  booking stands with no event. The other providers name a deleted event by the
  id the meeting itself carries.

  A row that has the event's address already is a sync's, which read more of the
  event than was written, and is left to the syncs. One without it was queued
  for a create that has now landed.

  Always returns `:ok`, as `write_through_update/2` does and for its reason.
  """
  @spec cache_created(map(), CreatedEvent.t(), map()) :: :ok
  def cache_created(
        %{calendar_integration_id: integration_id} = meeting,
        %CreatedEvent{uid: uid, provider_event_id: href, calendar_id: calendar_id} = created,
        event_data
      )
      when is_integer(integration_id) and is_binary(uid) and is_binary(href) and
             is_binary(calendar_id) do
    with {:ok, integration} <- CalendarIntegrationQueries.get(integration_id),
         true <- ProviderConfig.caldav_based?(integration.provider),
         {:ok, :written} <- put_created(integration, created_event(created, meeting, event_data)) do
      Availability.changed(meeting.organizer_user_id)
      SyncBroadcast.broadcast_cache_update(meeting.organizer_user_id, [uid])
    else
      {:error, reason} -> log_write_through_failure(meeting, reason)
      _another_provider_or_cached -> :ok
    end
  rescue
    error ->
      ErrorTracking.report_error(error, __STACKTRACE__, %{meeting_id: meeting.id})
  end

  def cache_created(_meeting, _created, _event_data), do: :ok

  defp put_created(integration, event) do
    IntegrationCacheQueries.under_lock(integration.id, fn ->
      case ProviderCalendarEventQueries.get_by_uid(integration.id, event.uid) do
        {:ok, %{provider_event_id: href}} when is_binary(href) ->
          :cached

        _queued_or_none ->
          # The upsert keeps the content of a row whose change is still queued.
          QueueQueries.mark_synced(integration.id, event.uid, event.etag)

          case Sync.upsert_cache(integration, [event]) do
            {:ok, _count} -> :written
            {:error, reason} -> Repo.rollback(reason)
          end
      end
    end)
  end

  # What a sync would read of it: `ICalBuilder` writes a booking's times in UTC,
  # whatever zone `event_data` names. The document is left out, since only a read
  # gives the server's (`CreatedEvent`).
  defp created_event(created, meeting, event_data) do
    CalendarEvent.new!(%{
      uid: created.uid,
      calendar_integration_id: meeting.calendar_integration_id,
      provider: :caldav,
      provider_calendar_id: created.calendar_id,
      provider_event_id: created.provider_event_id,
      etag: created.etag,
      summary: event_data.summary,
      description: event_data.description,
      location: event_data.location,
      status: event_data.status,
      transparency: event_data.transparency,
      all_day: false,
      start_at: event_data.start_time,
      end_at: event_data.end_time,
      timezone: "Etc/UTC",
      synced_at: Clock.utc_now(),
      created_by_tymeslot: true
    })
  end

  @doc """
  Asks for a sync after a write that took `meeting`'s event off a time it
  blocked, when its calendar is an Exchange one: the times a mailbox blocks are
  cached apart from its events (`Exchange.SyncCycle`), so the old one would
  stay blocked until the next scheduled sync. Does nothing for any other
  provider.
  """
  @spec free_old_time(map()) :: :ok
  def free_old_time(%{calendar_integration_id: nil}), do: :ok

  def free_old_time(meeting) do
    with {:ok, integration} <- CalendarIntegrationQueries.get(meeting.calendar_integration_id),
         true <- ProviderConfig.ews?(integration.provider),
         {:error, reason} <- SyncSchedule.request_sync_unless_backing_off(integration) do
      Logger.warning("Could not request a sync after changing a booking's event",
        meeting_id: meeting.id,
        reason: LogFormat.reason(reason)
      )
    end

    :ok
  end

  defp frees_time?(cached_event, event_data) do
    cached_event.transparency != Atom.to_string(event_data.transparency) or
      not same_instant?(cached_event.start_at, event_data.start_time) or
      not same_instant?(cached_event.end_at, event_data.end_time)
  end

  # An event made all-day in Outlook has no instants cached, and is written
  # with none while it keeps its host's time.
  defp same_instant?(nil, _written), do: false
  defp same_instant?(_cached, %Date{}), do: false
  defp same_instant?(cached, written), do: DateTime.compare(cached, written) == :eq

  @doc """
  Drops the cached copy of `event_id`, an event of `meeting`'s calendar that
  was deleted on the provider, so the grid stops showing it.
  """
  @spec forget(map(), String.t()) :: :ok
  def forget(%{calendar_integration_id: integration_id} = meeting, event_id)
      when is_integer(integration_id) do
    ProviderCalendarEventQueries.delete_by_provider_event_ids(integration_id, [event_id])
    Availability.changed(meeting.organizer_user_id)
    SyncBroadcast.broadcast_cache_update(meeting.organizer_user_id, [])
    :ok
  end

  def forget(_meeting, _event_id), do: :ok

  @doc """
  Records that `meeting`'s own event, which Tymeslot has deleted, no longer
  blocks its host's time. The deletion runs after the booking has given its time
  up, so whoever read the calendar in between found the event still there.

  Drops the event's cached row as well when its calendar is a CalDAV one: the
  counterpart of `cache_created/3`. The rows of any other provider are left to
  the next sync, and so is a series the host made of the event.
  """
  @spec forget_deleted(map()) :: :ok
  def forget_deleted(meeting) do
    dropped_uids = drop_created_row(meeting)
    Availability.changed(meeting.organizer_user_id)

    if dropped_uids != [],
      do: SyncBroadcast.broadcast_cache_update(meeting.organizer_user_id, dropped_uids)

    :ok
  end

  defp drop_created_row(%{calendar_integration_id: integration_id, calendar_uid: uid})
       when is_integer(integration_id) and is_binary(uid) do
    with {:ok, integration} <- CalendarIntegrationQueries.get(integration_id),
         true <- ProviderConfig.caldav_based?(integration.provider),
         {:ok, :deleted} <- ProviderCalendarEventQueries.delete_by_uid(integration_id, uid) do
      [uid]
    else
      _nothing_dropped -> []
    end
  end

  defp drop_created_row(_meeting), do: []

  defp log_write_through_failure(meeting, reason) do
    Logger.warning("Failed to write through outbound calendar update to local cache",
      meeting_id: meeting.id,
      reason: LogFormat.reason(reason)
    )

    :ok
  end

  # `CalendarEventLink` is this project's one rule for "this cached provider
  # event is that meeting": the two match when they share any non-blank
  # identifier, within a single integration. Going through it rather than
  # hand-rolling a lookup order matters here specifically, because the grid
  # dedup this write-through exists to correct
  # (`CalendarGrid.BookingEvents.list_for_range/5`) links the two sides by that
  # same rule — so any narrower rule here would silently fail to update exactly
  # the rows the grid had already decided were linked.
  defp find_cached_event(meeting) do
    ProviderCalendarEventQueries.get_by_identifiers(
      meeting.calendar_integration_id,
      CalendarEventLink.identifiers(meeting)
    )
  end

  # `status` and `transparency` belong here because the push carries them and
  # they are not always the same as last time: approving a pending booking
  # flips its event TENTATIVE → CONFIRMED through this very "update" action
  # (`Tymeslot.Meetings.Approval`), and `show_as_free` decides whether the row
  # blocks time at all (`CalendarEvent.blocking?/1`). Writing the new times
  # while leaving those two behind produced a row that looked freshly synced
  # and still claimed the old status.
  #
  # `timezone` is left out for the opposite reason: `event_data.timezone` is
  # the booker's display zone, not the event's TZID, and `ICalBuilder` emits
  # UTC with no TZID at all — so writing it invents a value the provider never
  # reports back and the next inbound sync clears again.
  defp update_cached_event(cached_event, event_data) do
    attrs =
      %{
        summary: event_data.summary,
        description: event_data.description,
        location: event_data.location,
        status: Atom.to_string(event_data.status),
        transparency: Atom.to_string(event_data.transparency)
      }
      |> Map.merge(timing_attrs(event_data))
      |> Map.merge(conference_attrs(cached_event, event_data))

    ProviderCalendarEventQueries.update_after_outbound_push(cached_event, attrs)
  end

  # An event the host made all-day and the write left so
  # (`Tymeslot.Meetings.CalendarWriteTiming`) keeps the time it is cached with
  # until a sync has read it.
  defp timing_attrs(%{start_time: %DateTime{} = start_at, end_time: end_at}),
    do: %{start_at: start_at, end_at: end_at}

  defp timing_attrs(_all_day), do: %{}

  # A Google event's conference change goes onto the cached raw event, where
  # `MeetingProvisioning.booking_event_update_fields/1` looks for the Meet a
  # booking asked for: a booking moved off Meet before a sync brought the
  # requested Meet back would otherwise leave it on the guest's event.
  defp conference_attrs(cached_event, %{conference_data: change}),
    do: %{provider_metadata: ConferenceData.put_on_event(cached_event.provider_metadata, change)}

  defp conference_attrs(_cached_event, _event_data), do: %{}
end
