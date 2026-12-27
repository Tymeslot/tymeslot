defmodule Tymeslot.Meetings.CalendarEventMapping do
  @moduledoc """
  Records which provider event a meeting is synced to, once
  `Tymeslot.Meetings.CalendarEventSync` has created one, and cleans up after
  a create whose mapping cannot be kept.

  A meeting carries the event it owns as `calendar_uid` (the CalDAV family)
  or `provider_event_id` (every other provider), together with the
  integration and calendar path it was written to. An event the meeting does
  not end up carrying is an orphan that blocks its host's time, so it is
  deleted again, best effort, by the identifier the create returned.
  """

  alias Ecto.UUID
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Integrations.Calendar.Events, as: CalendarEvents
  alias Tymeslot.Meetings.CalendarEventStandingQueries
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema
  require Logger

  @doc """
  The identifier the meeting's event is addressed by on its provider:
  `provider_event_id` when one is recorded, else `calendar_uid`.

  Never `meeting.uid`: that is the booking's cancel/reschedule capability,
  and whatever is returned here is sent to the provider and logged.
  """
  @spec event_identifier(MeetingSchema.t()) :: String.t() | nil
  def event_identifier(%{provider_event_id: id}) when is_binary(id) and byte_size(id) > 0,
    do: id

  def event_identifier(meeting), do: meeting.calendar_uid

  @doc """
  Whether the meeting is known to have an event: a provider's id for one, or an
  external identifier in `calendar_uid` (copied from `uid` when that column was
  added). A CalDAV event is keyed by the UID the meeting was given at booking,
  so one that was written cannot be told from one that was not.
  """
  @spec recorded?(MeetingSchema.t()) :: boolean()
  def recorded?(%{provider_event_id: id}) when is_binary(id) and byte_size(id) > 0, do: true
  def recorded?(%{calendar_uid: nil}), do: false
  def recorded?(%{calendar_uid: uid}), do: UUID.cast(uid) == :error

  @doc """
  Whether Tymeslot itself deleted the event the meeting carries, as it does
  when the host asks for a new time. The id is kept, since the key of the next
  create derives from it (`with_creation_key/2`), and says nothing of an event
  the host may have moved or deleted.
  """
  @spec deleted?(MeetingSchema.t()) :: boolean()
  def deleted?(%{deleted_calendar_event_id: nil}), do: false
  def deleted?(%{deleted_calendar_event_id: id} = meeting), do: event_identifier(meeting) == id

  @doc "Records that Tymeslot has deleted the event `meeting` carries (`deleted?/1`)."
  @spec record_deleted(MeetingSchema.t()) :: :ok
  def record_deleted(meeting),
    do: CalendarEventStandingQueries.put_deleted(meeting, event_identifier(meeting))

  @doc """
  Whether the event the meeting carries is known to have stood in its calendar:
  Tymeslot wrote it, or a sync found it there. Of any other, one that is
  missing may have been so for as long as the booking exists, which is no news
  to act on.
  """
  @spec seen?(MeetingSchema.t()) :: boolean()
  def seen?(%{seen_calendar_event_id: nil}), do: false
  def seen?(%{seen_calendar_event_id: id} = meeting), do: event_identifier(meeting) == id

  @doc """
  Records that the event `meeting` carries stands, Tymeslot having just written
  to it (`seen?/1`), which takes back that it was deleted (`deleted?/1`) or that
  the host was told it is missing (`missing_notice/1`).
  """
  @spec record_standing(MeetingSchema.t()) :: :ok
  def record_standing(meeting) do
    if known_to_stand?(meeting),
      do: :ok,
      else: CalendarEventStandingQueries.put_seen(meeting, event_identifier(meeting))
  end

  @doc """
  As `record_standing/1`, for an event a read of `integration` found, but for one
  Tymeslot has deleted: the read may have begun before the deletion. Pass the
  integration as it was read before the calendar was: a find in an account it has
  since been reconnected from is not recorded.
  """
  @spec record_found(CalendarIntegrationSchema.t(), MeetingSchema.t()) :: :ok
  def record_found(integration, meeting) do
    if known_to_stand?(meeting),
      do: :ok,
      else:
        CalendarEventStandingQueries.put_seen_by_read(
          integration,
          meeting,
          event_identifier(meeting)
        )
  end

  defp known_to_stand?(%{deleted_calendar_event_id: nil, missing_event_notice: nil} = meeting),
    do: seen?(meeting)

  defp known_to_stand?(_meeting), do: false

  @doc """
  What a host told that the meeting's event is missing was told: which event,
  and for which time. The same again is no news to them; a booking moved since,
  or given another event, is.
  """
  @spec missing_notice(MeetingSchema.t()) :: String.t()
  def missing_notice(meeting),
    do: "#{event_identifier(meeting)}@#{DateTime.to_unix(meeting.start_time)}"

  @doc "Whether the host has been told that the meeting's event is missing, as it stands."
  @spec missing_told?(MeetingSchema.t()) :: boolean()
  def missing_told?(%{missing_event_notice: nil}), do: false
  def missing_told?(meeting), do: meeting.missing_event_notice == missing_notice(meeting)

  @doc """
  Puts the key naming this create of the meeting's event into `event_data`,
  so that a retry is answered with the event an earlier attempt wrote but
  never heard back about, rather than writing a second: by the provider itself
  where it can replay a create (Outlook's `transactionId`), and otherwise by
  `Tymeslot.Integrations.Calendar.Google.KeyedCreate` and
  `Tymeslot.Integrations.Calendar.Exchange.KeyedCreate`.

  The key carries the event the new one supersedes (the meeting's own UID on
  its first create), so a deliberate re-create, after the event was deleted,
  while it moves calendars or when it is replaced, is a new create and not a
  replay.
  """
  @spec with_creation_key(map(), MeetingSchema.t()) :: map()
  def with_creation_key(event_data, meeting),
    do: Map.put(event_data, :creation_key, creation_key(meeting))

  @doc """
  The key a create of the meeting's event as it stands is named by
  (`with_creation_key/2`). Given to a delete, it names the event such a create
  may have written without the meeting ever learning its id.
  """
  @spec creation_key(MeetingSchema.t()) :: String.t()
  def creation_key(meeting), do: "#{meeting.id}:#{event_identifier(meeting)}"

  @doc """
  Persists the provider mapping after a successful create. If that fails, the
  event exists and the meeting does not name it, so it is deleted again before
  the error is returned.

  A retry of the create would mostly find the event: at the meeting's own UID on
  CalDAV, and by its creation key (`with_creation_key/2`) on Google, Outlook and
  Exchange. The deletion is for when none comes, since the booking may be
  cancelled first, and for a retry the provider does not recognise, such as
  Outlook's for a booking that has moved. A failed deletion therefore leaves an
  orphan only then.
  """
  @spec persist_or_compensate(MeetingSchema.t(), CreatedEvent.t()) :: :ok | {:error, term()}
  def persist_or_compensate(meeting, %CreatedEvent{} = created) do
    case persist(meeting, created, %{}) do
      :ok ->
        :ok

      {:error, reason} ->
        compensate_orphan(meeting, created)
        {:error, reason}
    end
  end

  @doc """
  Best-effort deletion of an event that was created on the provider but whose
  mapping could not be persisted. Uses the provider identifier returned by the
  create call so the delete targets the exact orphan, independent of whatever
  (stale, unpersisted) UID the meeting still carries.
  """
  @spec compensate_orphan(MeetingSchema.t(), CreatedEvent.t()) :: :ok
  def compensate_orphan(meeting, %CreatedEvent{} = created) do
    Logger.warning(
      "Calendar mapping persistence failed after create; deleting orphaned event to keep retry idempotent",
      meeting_id: meeting.id
    )

    discard(meeting, created)
  end

  @doc """
  Deletes an event just created on the provider that the meeting will not
  carry, by the identifier the create returned. Best effort: a failure is
  logged and still returns `:ok`.
  """
  @spec discard(MeetingSchema.t(), CreatedEvent.t()) :: :ok
  def discard(meeting, %CreatedEvent{} = created) do
    case CreatedEvent.local_uid(created) do
      nil -> :ok
      identifier -> delete_orphan(meeting, identifier, address(created))
    end
  end

  # The id a provider minted is named as one: it is not a UID.
  defp address(%CreatedEvent{uid: nil, provider_event_id: id}), do: [provider_event_id: id]
  defp address(_keyed_by_uid), do: []

  defp delete_orphan(meeting, identifier, opts) do
    case CalendarEvents.delete_event(identifier, meeting, opts) do
      :ok ->
        :ok

      {:error, :not_found} ->
        :ok

      other ->
        Logger.error("Failed to delete orphaned calendar event after persistence failure",
          meeting_id: meeting.id,
          result: LogFormat.reason(other)
        )

        :ok
    end
  end

  @doc """
  Persists which integration and calendar path were used for creation, with
  the provider's identifier for the new event. `base_attrs` go into the same
  write. With no integration to name, a plain create records nothing, as it
  always has; a write that carries `base_attrs` still records the new event,
  since a replacement must never leave the meeting on the event it is about
  to delete.
  """
  @spec persist(MeetingSchema.t(), CreatedEvent.t(), map()) :: :ok | {:error, term()}
  def persist(meeting, created, base_attrs) do
    case CalendarEvents.get_booking_integration_info(meeting) do
      {:ok, %{integration_id: integration_id, calendar_path: calendar_path}} ->
        attrs =
          Map.merge(base_attrs, %{
            calendar_integration_id: integration_id,
            calendar_path: calendar_path
          })

        write_calendar_mapping(meeting, put_provider_mapping(attrs, created))

      _no_integration_info when map_size(base_attrs) == 0 ->
        :ok

      _no_integration_info ->
        write_calendar_mapping(meeting, put_provider_mapping(base_attrs, created))
    end
  end

  defp write_calendar_mapping(meeting, attrs) do
    case MeetingQueries.update_meeting(meeting, attrs) do
      {:ok, _updated} ->
        :ok

      {:error, changeset} ->
        Logger.error("Failed to persist calendar mapping",
          meeting_id: meeting.id,
          error: LogFormat.reason(changeset.errors)
        )

        {:error, :calendar_mapping_persistence_failed}
    end
  end

  # A provider that reported an iCalendar UID (the CalDAV family) has confirmed
  # the value the meeting's event is keyed by, which is `calendar_uid`. It is
  # never written to `uid`: that is the booking's public identifier, already
  # embedded in the links the attendee was sent. Every other provider answers
  # with an identifier it minted, which belongs in `provider_event_id`:
  # writing it to `calendar_uid` would key the meeting by a value no sync ever
  # produces.
  #
  # A CalDAV create also reports the resource's href, which is deliberately
  # not persisted here. `calendar_event_identifier/1` hands
  # `provider_event_id` back as the uid of the next write, and an href is not
  # one. It belongs on the cached grid row, which addresses events by URL.
  #
  # The iCalendar UID of an event with an id of its own always goes with that
  # id: one left from an earlier event would find the wrong event.
  defp put_provider_mapping(attrs, %CreatedEvent{uid: uid}) when is_binary(uid),
    do:
      Map.merge(attrs, %{
        calendar_uid: uid,
        provider_event_ical_uid: nil,
        seen_calendar_event_id: uid,
        deleted_calendar_event_id: nil,
        missing_event_notice: nil
      })

  defp put_provider_mapping(attrs, %CreatedEvent{provider_event_id: id} = created)
       when is_binary(id),
       do:
         Map.merge(attrs, %{
           provider_event_id: id,
           provider_event_ical_uid: created.ical_uid,
           seen_calendar_event_id: id,
           deleted_calendar_event_id: nil,
           missing_event_notice: nil
         })

  defp put_provider_mapping(attrs, %CreatedEvent{}), do: attrs
end
