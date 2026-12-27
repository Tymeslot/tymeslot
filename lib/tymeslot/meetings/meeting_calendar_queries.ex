defmodule Tymeslot.Meetings.MeetingCalendarQueries do
  @moduledoc """
  Database queries for calendar integration lookups and sync-status management.

  Handles finding meetings by external provider identifiers and updating the
  `calendar_sync_status` field that tracks divergence between Tymeslot and an
  external calendar provider.
  """

  import Ecto.Query, warn: false

  alias Tymeslot.Meetings.CalendarEventLink
  alias Tymeslot.Meetings.GuestQueries
  alias Tymeslot.Meetings.GuestSchema, as: Guest
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Meetings.ParticipantSchema, as: Participant
  alias Tymeslot.Repo

  @doc """
  Records that the meeting's calendar event is to be created from `now` on
  (`provisioning_started_at`), writing nothing else.
  """
  @spec put_provisioning_started(String.t(), DateTime.t()) :: :ok
  def put_provisioning_started(meeting_id, %DateTime{} = now) do
    Meeting
    |> where([m], m.id == ^meeting_id)
    |> Repo.update_all(set: [provisioning_started_at: DateTime.truncate(now, :second)])

    :ok
  end

  @doc """
  Sets the meeting's `calendar_path`, while its event is still the one
  `meeting` names: a meeting Tymeslot has since written to another calendar
  or integration keeps what that write recorded. The event has been found
  again, so its host has not been told should it go missing from there.
  """
  @spec put_calendar_path(Meeting.t(), String.t()) :: :ok
  def put_calendar_path(%Meeting{} = meeting, calendar_path) do
    Meeting
    |> where([m], m.id == ^meeting.id)
    |> where([m], m.calendar_integration_id == ^meeting.calendar_integration_id)
    |> where([m], m.calendar_uid == ^meeting.calendar_uid)
    |> where([m], fragment("? IS NOT DISTINCT FROM ?", m.calendar_path, ^meeting.calendar_path))
    |> Repo.update_all(
      set: [
        calendar_path: calendar_path,
        missing_event_notice: nil,
        updated_at: DateTime.utc_now(:second)
      ]
    )

    :ok
  end

  @doc """
  Points the meeting at `event_id` in the calendar `calendar_path`, the event
  the provider gave a new id when the host moved it there, while the meeting
  still names the event it was read with. The event was found there, so it is
  the one seen to stand (`CalendarEventMapping.seen?/1`). A room that is the
  booking's own event (`Tymeslot.Integrations.Video.EventRoom`) follows it.
  """
  @spec put_moved_event(Meeting.t(), String.t(), String.t() | nil) :: :ok
  def put_moved_event(%Meeting{} = meeting, event_id, calendar_path) do
    Meeting
    |> where([m], m.id == ^meeting.id)
    |> where([m], m.calendar_integration_id == ^meeting.calendar_integration_id)
    |> where(
      [m],
      fragment("? IS NOT DISTINCT FROM ?", m.provider_event_id, ^meeting.provider_event_id)
    )
    |> update([m],
      set: [
        provider_event_id: ^event_id,
        seen_calendar_event_id: ^event_id,
        missing_event_notice: nil,
        calendar_path: ^(calendar_path || meeting.calendar_path),
        video_room_id:
          fragment(
            "CASE WHEN ? = ? THEN ? ELSE ? END",
            m.video_room_id,
            m.provider_event_id,
            type(^event_id, m.video_room_id),
            m.video_room_id
          ),
        updated_at: ^DateTime.utc_now(:second)
      ]
    )
    |> Repo.update_all([])

    :ok
  end

  @doc """
  Finds a meeting by its external provider event ID and calendar integration.

  Returns `{:ok, meeting}` if found, `{:error, :not_found}` otherwise.
  """
  @spec get_by_provider_event_id(integer(), String.t()) ::
          {:ok, Meeting.t()} | {:error, :not_found}
  def get_by_provider_event_id(calendar_integration_id, provider_event_id) do
    result =
      Meeting
      |> where(
        [m],
        m.calendar_integration_id == ^calendar_integration_id and
          m.provider_event_id == ^provider_event_id
      )
      |> limit(1)
      |> Repo.one()

    case result do
      nil -> {:error, :not_found}
      meeting -> {:ok, meeting}
    end
  end

  @doc """
  Returns the subset of `identifiers` that belong to one of the meetings
  `organizer_user_id` organises, whatever the meeting's status and whichever
  integration it was written through.

  For a caller that only needs to know whether an event is one of the
  organiser's own bookings: the identifiers are distinct enough across
  namespaces (see `Tymeslot.Meetings.CalendarEventLink`) that no integration
  scope is needed, and dropping it keeps a booking written through an
  integration that was since reconnected recognisable. Blank identifiers are
  dropped.
  """
  @spec organizer_calendar_identifiers(integer(), [String.t() | nil]) :: MapSet.t(String.t())
  def organizer_calendar_identifiers(organizer_user_id, identifiers) when is_list(identifiers) do
    case Enum.reject(identifiers, &CalendarEventLink.blank_identifier?/1) do
      [] ->
        MapSet.new()

      ids ->
        Meeting
        |> where(
          [m],
          m.organizer_user_id == ^organizer_user_id and
            (m.provider_event_id in ^ids or m.calendar_uid in ^ids)
        )
        |> select([m], [m.provider_event_id, m.calendar_uid])
        |> Repo.all()
        |> List.flatten()
        |> Enum.reject(&CalendarEventLink.blank_identifier?/1)
        |> MapSet.new()
    end
  end

  @doc """
  Returns the meetings linked to `calendar_integration_id` that share any of
  `identifiers`, keyed by **every** identifier each matched meeting carries.

  The keys are what makes this usable in a loop: a caller holding a cached
  provider event can look the meeting up under whichever identifier it has,
  without knowing which of the two the provider family populates. See
  `Tymeslot.Meetings.CalendarEventLink` for the identity rule.

  Blank identifiers are dropped — they cannot be keyed. Use this instead of
  `get_by_provider_event_id/2` in loops to avoid N+1 queries.

  With `drawn_for: user_id` only that organiser's meetings the calendar
  draws (`MeetingState.where_drawn/1`) are considered, so a cancelled
  meeting sharing an identifier cannot take the place of a live one.
  """
  @spec list_by_calendar_identifiers(integer(), [String.t() | nil], keyword()) :: %{
          String.t() => Meeting.t()
        }
  def list_by_calendar_identifiers(calendar_integration_id, identifiers, opts \\ [])

  def list_by_calendar_identifiers(_calendar_integration_id, [], _opts), do: %{}

  def list_by_calendar_identifiers(calendar_integration_id, identifiers, opts)
      when is_list(identifiers) do
    case Enum.reject(identifiers, &CalendarEventLink.blank_identifier?/1) do
      [] ->
        %{}

      ids ->
        Meeting
        |> where(
          [m],
          m.calendar_integration_id == ^calendar_integration_id and
            (m.provider_event_id in ^ids or m.calendar_uid in ^ids)
        )
        |> only_drawn_for(Keyword.get(opts, :drawn_for))
        |> Repo.all()
        |> Enum.flat_map(fn meeting ->
          Enum.map(CalendarEventLink.identifiers(meeting), &{&1, meeting})
        end)
        |> Map.new()
    end
  end

  defp only_drawn_for(query, nil), do: query

  defp only_drawn_for(query, organizer_user_id) do
    query
    |> where([m], m.organizer_user_id == ^organizer_user_id)
    |> MeetingState.where_drawn()
  end

  defmacrop booked_calendar(path, default),
    do: quote(do: fragment("COALESCE(NULLIF(?, ''), ?)", unquote(path), unquote(default)))

  # A host's bookings of a year fit; more are taken in turn, run by run.
  @max_outside 500

  @doc """
  The meetings of `calendar_integration_id` not over at `now` that have an event
  in another calendar than `calendar_ids`. One that names no calendar is in
  `default_calendar_id`. At most #{@max_outside}, picked at random.
  """
  @spec list_upcoming_outside_calendars(integer(), [String.t()], String.t(), DateTime.t()) ::
          [Meeting.t()]
  def list_upcoming_outside_calendars(
        calendar_integration_id,
        calendar_ids,
        default_calendar_id,
        %DateTime{} = now
      ) do
    calendar_integration_id
    |> upcoming_with_event(now)
    |> where([m], booked_calendar(m.calendar_path, ^default_calendar_id) not in ^calendar_ids)
    |> order_by(fragment("RANDOM()"))
    |> limit(@max_outside)
    |> Repo.all()
  end

  @doc """
  The meetings of `calendar_integration_id` not over at `now`, and starting
  before `until`, that have an event in one of `calendar_ids`. One that names no
  calendar is in `default_calendar_id`.
  """
  @spec list_upcoming_in_calendars(
          integer(),
          [String.t()],
          String.t(),
          {now :: DateTime.t(), until :: DateTime.t()}
        ) :: [Meeting.t()]
  def list_upcoming_in_calendars(
        calendar_integration_id,
        calendar_ids,
        default_calendar_id,
        {now, until}
      ) do
    calendar_integration_id
    |> upcoming_with_event(now)
    |> where([m], m.start_time < ^until)
    |> where([m], booked_calendar(m.calendar_path, ^default_calendar_id) in ^calendar_ids)
    |> Repo.all()
  end

  defp upcoming_with_event(calendar_integration_id, now) do
    Meeting
    |> where([m], m.calendar_integration_id == ^calendar_integration_id)
    |> where([m], m.end_time > ^now)
    |> where([m], not is_nil(m.provider_event_id) and m.provider_event_id != "")
    |> MeetingState.where_expects_calendar_event()
  end

  @doc """
  The calendar links of the meetings on any of `integration_ids` whose
  provider event id is one of `provider_event_ids` or whose `calendar_uid` is
  one of `uids`, as `{calendar_integration_id, provider_event_id,
  calendar_uid}`: one query for what `get_by_provider_event_id/2` and
  `get_by_calendar_uid_and_integration/2` answer one event at a time. The
  caller pairs each link with its event by integration.
  """
  @spec list_calendar_links([integer()], [String.t()], [String.t()]) :: [
          {integer(), String.t() | nil, String.t() | nil}
        ]
  def list_calendar_links([], _provider_event_ids, _uids), do: []
  def list_calendar_links(_integration_ids, [], []), do: []

  def list_calendar_links(integration_ids, provider_event_ids, uids) do
    Meeting
    |> where(
      [m],
      m.calendar_integration_id in ^integration_ids and
        (m.provider_event_id in ^provider_event_ids or m.calendar_uid in ^uids)
    )
    |> select([m], {m.calendar_integration_id, m.provider_event_id, m.calendar_uid})
    |> Repo.all()
  end

  @doc """
  Finds a meeting by the UID its calendar event carries (`calendar_uid`) and
  its calendar integration.

  Returns `{:ok, meeting}` if found, `{:error, :not_found}` otherwise.
  """
  @spec get_by_calendar_uid_and_integration(integer(), String.t()) ::
          {:ok, Meeting.t()} | {:error, :not_found}
  def get_by_calendar_uid_and_integration(calendar_integration_id, calendar_uid) do
    result =
      Meeting
      |> where(
        [m],
        m.calendar_integration_id == ^calendar_integration_id and
          m.calendar_uid == ^calendar_uid
      )
      |> limit(1)
      |> Repo.one()

    case result do
      nil -> {:error, :not_found}
      meeting -> {:ok, meeting}
    end
  end

  @doc """
  Clears `calendar_sync_status` on a meeting, but only while it reads
  `"externally_modified"`.

  Never `"externally_deleted"`: such a meeting has been cancelled for it, or is
  about to be, and its status is the record of why, so it must survive.
  Filtering in the `WHERE` rather than round-tripping the row keeps this safe to
  call for every event of a sync pass, which is how it is used — the
  overwhelmingly common outcome is that there was nothing to clear.

  Always returns `:ok`; a meeting that is not flagged, or no longer exists, is
  not an error at this call site.
  """
  @spec clear_external_modification(String.t()) :: :ok
  def clear_external_modification(meeting_id) do
    Meeting
    |> where([m], m.id == ^meeting_id and m.calendar_sync_status == :externally_modified)
    |> Repo.update_all(
      set: [
        calendar_sync_status: nil,
        calendar_sync_status_dismissed_at: nil,
        updated_at: DateTime.utc_now(:second)
      ]
    )

    :ok
  end

  @doc """
  Moves a meeting's end to `end_time`, with its duration, while its start is
  still the one the provider event was compared against and it still expects
  a provider event (`MeetingState.where_expects_calendar_event/1`). A meeting
  rescheduled, cancelled or sent a reschedule request in the meantime is left
  alone: the end was read against what it was before.

  The new end is the one the host's calendar shows, so it becomes the
  meeting's `seen_calendar_end_time` too.

  The new end is a new revision of every calendar entry that carries the
  meeting, so the meeting's `ical_sequence` advances, and so does each live
  group seat's, which is a calendar entry of its own: an update sent at an
  unchanged sequence is ignored by calendar clients.

  Every seat that will be told (the booker, each live participant, each live
  guest) keeps the end it knew as its `notified_end_time`, unless an earlier
  change is still unannounced, in which case it keeps the end it was last
  told. The row is locked first, so the end it knew is the one replaced here.

  Returns `{:ok, meeting}`, or `{:error, :not_found}` if no row matched.
  """
  @spec update_end_time(Meeting.t(), DateTime.t()) :: {:ok, Meeting.t()} | {:error, :not_found}
  def update_end_time(%Meeting{id: id, start_time: start_time}, %DateTime{} = end_time) do
    Repo.transaction(fn ->
      previous_end =
        Meeting
        |> where([m], m.id == ^id and m.start_time == ^start_time)
        |> MeetingState.where_expects_calendar_event()
        |> lock("FOR UPDATE")
        |> select([m], m.end_time)
        |> Repo.one()

      if is_nil(previous_end), do: Repo.rollback(:not_found)

      Meeting
      |> where([m], m.id == ^id)
      |> update([m],
        set: [
          end_time: ^end_time,
          duration: ^DateTime.diff(end_time, start_time, :minute),
          notified_end_time: fragment("COALESCE(?, ?)", m.notified_end_time, ^previous_end),
          seen_calendar_end_time: ^end_time,
          updated_at: ^DateTime.utc_now(:second)
        ],
        inc: [ical_sequence: 1]
      )
      |> Repo.update_all([])

      ParticipantQueries.record_end_change(id, previous_end)
      GuestQueries.record_end_change(id, previous_end)

      case MeetingQueries.get_meeting(id) do
        {:ok, meeting} -> meeting
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  Records `end_time` as the end the host's calendar event showed for the
  meeting at this sync (`seen_calendar_end_time`).
  """
  @spec put_seen_calendar_end(String.t(), DateTime.t()) :: :ok
  def put_seen_calendar_end(meeting_id, %DateTime{} = end_time) do
    Meeting
    |> where([m], m.id == ^meeting_id)
    |> Repo.update_all(set: [seen_calendar_end_time: end_time])

    :ok
  end

  @doc """
  Forgets the end the host's calendar last showed for the meeting, until the
  next write of its event, or the next sync, records one.
  """
  @spec forget_seen_calendar_end(String.t()) :: :ok
  def forget_seen_calendar_end(meeting_id) do
    Meeting
    |> where([m], m.id == ^meeting_id)
    |> Repo.update_all(set: [seen_calendar_end_time: nil])

    :ok
  end

  @doc """
  Records that Tymeslot has written the meeting's event to end at `end_time`,
  with the meeting's own start: what the calendar shows from then on. Left alone
  when anything else has recorded an end since `meeting` was read, such as a sync
  that followed the host's change of it.
  """
  @spec put_written_end(Meeting.t(), DateTime.t()) :: :ok
  def put_written_end(%Meeting{} = meeting, %DateTime{} = end_time) do
    end_time = DateTime.truncate(end_time, :second)

    if meeting.seen_calendar_end_time != end_time or meeting.accepted_calendar_start_time do
      Meeting
      |> where([m], m.id == ^meeting.id)
      |> where(
        [m],
        fragment(
          "? IS NOT DISTINCT FROM ?",
          m.seen_calendar_end_time,
          ^meeting.seen_calendar_end_time
        )
      )
      |> Repo.update_all(
        set: [seen_calendar_end_time: end_time, accepted_calendar_start_time: nil]
      )
    end

    :ok
  end

  @doc """
  Records the calendar event's timing later syncs measure the meeting
  against (`Calendar.TimingChange`): `accepted_start` as its
  `accepted_calendar_start_time`, nil when the calendar shows the meeting's
  own start, and `seen_end` as its `seen_calendar_end_time`, left as it is
  when nil.
  """
  @spec put_calendar_baseline(String.t(), DateTime.t() | nil, DateTime.t() | nil) :: :ok
  def put_calendar_baseline(meeting_id, accepted_start, seen_end) do
    seen = if seen_end, do: [seen_calendar_end_time: seen_end], else: []

    Meeting
    |> where([m], m.id == ^meeting_id)
    |> Repo.update_all(set: [accepted_calendar_start_time: accepted_start] ++ seen)

    :ok
  end

  @doc """
  Forgets every seat's `notified_end_time` (the booker's, each participant's,
  each guest's): the meeting's new times were just announced to all of them,
  so none has an end change left to hear about.
  """
  @spec clear_notified_ends(String.t()) :: :ok
  def clear_notified_ends(meeting_id) do
    for schema <- [Participant, Guest] do
      schema
      |> where([s], s.meeting_id == ^meeting_id and not is_nil(s.notified_end_time))
      |> Repo.update_all(set: [notified_end_time: nil])
    end

    Meeting
    |> where([m], m.id == ^meeting_id and not is_nil(m.notified_end_time))
    |> Repo.update_all(set: [notified_end_time: nil])

    :ok
  end

  @doc "Records that the booker has been told the meeting ends at `end_time`."
  @spec put_notified_end(String.t(), DateTime.t()) :: :ok
  def put_notified_end(meeting_id, %DateTime{} = end_time) do
    Meeting
    |> where([m], m.id == ^meeting_id)
    |> Repo.update_all(set: [notified_end_time: end_time])

    :ok
  end

  @doc """
  Atomically updates `calendar_sync_status` only when the current value differs.

  Returns `{:ok, meeting}` if the row was updated, `{:ok, :already_set}` if the
  status already matched (no email should be sent), or `{:error, :not_found}`.
  """
  @spec update_calendar_sync_status_if_changed(String.t(), Meeting.calendar_sync_status()) ::
          {:ok, Meeting.t()} | {:ok, :already_set} | {:error, :not_found}
  def update_calendar_sync_status_if_changed(meeting_id, status)
      when status in [:externally_deleted, :externally_modified] do
    {count, _rows} =
      Meeting
      |> where([m], m.id == ^meeting_id)
      |> where([m], m.calendar_sync_status != ^status or is_nil(m.calendar_sync_status))
      |> Repo.update_all(
        set: [
          calendar_sync_status: status,
          calendar_sync_status_dismissed_at: nil,
          updated_at: DateTime.utc_now(:second)
        ]
      )

    if count > 0 do
      MeetingQueries.get_meeting(meeting_id)
    else
      # No rows updated — either already set or not found. A single existence
      # check is still needed but the TOCTOU window is narrower since we only
      # branch here when count == 0 (row was not mutated).
      if Repo.exists?(where(Meeting, [m], m.id == ^meeting_id)) do
        {:ok, :already_set}
      else
        {:error, :not_found}
      end
    end
  end

  @doc """
  Sets `calendar_sync_status_dismissed_at` to the current UTC time for a meeting.

  Returns `{:ok, meeting}` on success or `{:error, :not_found}` if no row matched.
  """
  @spec dismiss_calendar_sync_status(String.t(), integer()) ::
          {:ok, Meeting.t()} | {:error, :not_found}
  def dismiss_calendar_sync_status(meeting_id, user_id) do
    now = DateTime.utc_now(:second)

    {count, _rows} =
      Meeting
      |> where([m], m.id == ^meeting_id and m.organizer_user_id == ^user_id)
      |> Repo.update_all(
        set: [
          calendar_sync_status_dismissed_at: now,
          updated_at: now
        ]
      )

    if count > 0 do
      MeetingQueries.get_meeting(meeting_id)
    else
      {:error, :not_found}
    end
  end
end
