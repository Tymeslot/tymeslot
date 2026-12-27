defmodule Tymeslot.Integrations.Calendar.CalDAV.QueueWiring do
  @moduledoc """
  Tags `provider_calendar_events` cache rows with a `sync_state` value so
  `OfflineQueue.flush/2` can replay a failed write on the next sync cycle.

  Sits between the domain (`CalendarEventWorker`, booking flows) and the
  cache table. Callers describe _what_ they tried to do — create, update,
  delete a meeting — and this module writes the correct queue marker
  provided the target integration is a CalDAV-family provider.

  Non-CalDAV providers (Google, Outlook) are silently no-op'd: they have
  their own retry surface and no offline queue reads from this table.

  ## Idempotency

  `tag/3` and `clear/2` are idempotent. Calling `tag/3` twice results in
  one cache row with the most recent `sync_state`. Calling `clear/2`
  when the row is already `synced` (or absent) is a no-op. This lets the
  worker call `clear/2` after every write that succeeds without checking
  prior state.

  ## Semantics of each action

    * `:create` → `sync_state: "locally_created"`; row carries the full
                  `event_data` so `OfflineQueue` can reconstruct the PUT.
    * `:update` → `sync_state: "locally_modified"`; same payload. A row still
                  waiting to be created takes the payload and stays
                  `"locally_created"` (`QueueQueries.upsert_queue_entry/1`).
    * `:delete` → `sync_state: "locally_deleted"`; minimum fields only —
                  a DELETE only needs the uid and the cached href.
                  `cancels_booking: true` in `event_data` marks the host's
                  own delete of a booking's calendar copy, whose replay
                  cancels the booking (`CalDAV.QueuedBooking`), unless the
                  booking is moved first (`withdraw_cancellation/1`).
  """

  require Logger

  alias Tymeslot.Integrations.Calendar.CalDAV.QueueQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.Runtime.CalendarPathResolver
  alias Tymeslot.Integrations.Calendar.Shared.ProviderCommon
  alias Tymeslot.Integrations.Shared.ReauthHandling
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Utils.UriUtils

  @type action :: :create | :update | :delete
  @typedoc """
  What a queue row is for: a meeting, whose event is keyed by its
  `calendar_uid`, or a calendar grid event target, keyed by its `uid`.
  """
  @type meeting ::
          MeetingSchema.t()
          | %{
              :uid => String.t(),
              :calendar_integration_id => integer(),
              optional(atom()) => term()
            }

  @doc """
  Tags a cache row for offline retry.

  `event_data` is the map produced by
  `Tymeslot.Meetings.CalendarEventBuilder.build_event_data/2`
  and carries the fields `OfflineQueue` will need to reconstruct the
  CalDAV write: `summary`, `start_time`, `end_time`, `location`, `timezone`.
  A `calendar_id` naming a writable calendar of the integration is where a
  row not cached yet is filed, and so where its create is replayed.

  Returns `:ok` on success, or `:ignored` when the meeting's integration
  is not a CalDAV-family provider. Never raises.
  """
  @spec tag(meeting(), action(), map()) :: :ok | :ignored
  def tag(%{calendar_integration_id: nil}, _action, _event_data), do: :ignored

  def tag(%{calendar_integration_id: integration_id} = meeting, action, event_data) do
    with {:ok, integration} <- fetch_integration(integration_id),
         true <- caldav_provider?(integration),
         [_head | _tail] <- integration.calendar_paths do
      attrs = build_attrs(meeting, integration, action, event_data)
      _result = QueueQueries.upsert_queue_entry(attrs)

      # A grid event target carries no meeting id.
      Logger.info("CalDAV queue wiring tagged cache row for offline retry",
        calendar_integration_id: integration_id,
        meeting_id: Map.get(meeting, :id),
        action: action
      )

      :ok
    else
      _not_caldav -> :ignored
    end
  end

  @doc """
  Clears a previously-tagged cache row back to `"synced"`.

  Called from the worker's success path so a row tagged on a transient
  failure earlier in the same Oban run is untagged once the retry
  succeeds. Matches on the integration and the event's UID and updates only
  if the row exists — a missing row is a no-op.

  Returns `:ok` regardless of outcome.
  """
  @spec clear(meeting(), String.t() | nil) :: :ok
  def clear(%{calendar_integration_id: nil}, _etag), do: :ok

  def clear(%{calendar_integration_id: integration_id} = meeting, etag) do
    _result = QueueQueries.mark_synced(integration_id, event_uid(meeting), etag)
    :ok
  end

  @doc """
  Has a delete the host queued for `meeting`'s event no longer cancel the
  booking, which has been given a new time since. The delete itself still goes
  out, and the update of the event then writes it afresh.

  To be called in the transaction that moves the meeting, whose lock on the row
  is what the replay of the delete waits for (`CalDAV.QueuedBooking`).
  """
  @spec withdraw_cancellation(MeetingSchema.t()) :: :ok
  def withdraw_cancellation(%{calendar_integration_id: integration_id, calendar_uid: uid})
      when is_integer(integration_id) and is_binary(uid),
      do: QueueQueries.withdraw_cancellation(integration_id, uid)

  def withdraw_cancellation(_meeting), do: :ok

  # The UID the provider event, and so its cache row, carries. A meeting's is
  # its `calendar_uid`: its `uid` is the booking's cancel/reschedule
  # capability and never reaches a calendar.
  defp event_uid(%MeetingSchema{calendar_uid: calendar_uid}), do: calendar_uid
  defp event_uid(%{uid: uid}), do: uid

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp fetch_integration(integration_id) do
    case CalendarIntegrationQueries.get(integration_id) do
      {:ok, integration} ->
        {:ok, integration}

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, :requires_reencryption, integration} ->
        ReauthHandling.flag(:calendar, integration)
        {:error, :requires_reencryption}
    end
  end

  defp caldav_provider?(%{provider: provider}) when is_binary(provider) do
    provider in ProviderConfig.caldav_based_provider_strings()
  end

  # The columns a local change may describe. Everything else on the cache row —
  # notably `organiser`, `attachments`, `links` and `provider_metadata` — is
  # server-sourced, so the queue neither writes nor erases it.
  @content_fields ~w(summary description location timezone visibility colour
                     attendees reminders recurrence_rule recurrence_exceptions
                     provider_event_id etag raw_ical)a

  # The attrs are the write: `QueueQueries.upsert_queue_entry/1` replaces
  # exactly the columns present here and leaves every other one on the existing
  # row untouched. So a field is supplied only when the local change actually
  # carried one. A queued delete, whose callers pass no content, therefore writes
  # nothing but the queue marker, leaving the `etag`, `provider_event_id` and
  # `raw_ical` the replay needs to address the event.
  #
  # The retry bookkeeping is reset deliberately: a new tag is a new intent, and
  # the attempt count and last error belong to the intent it replaces.
  defp build_attrs(meeting, integration, action, event_data) do
    now = DateTime.utc_now(:microsecond)
    event_data = normalize_event_data(event_data)

    %{
      uid: event_uid(meeting),
      calendar_integration_id: integration.id,
      provider: integration.provider,
      # Only meaningful on a first insert, since the upsert never replaces it.
      # The booking collection when no calendar was chosen, not the first
      # configured path (see `OfflineQueue`'s `collection_path/2`).
      provider_calendar_id:
        chosen_path(integration, event_data) || CalendarPathResolver.resolve(integration),
      synced_at: now,
      sync_state: sync_state_for(action),
      sync_attempts: 0,
      sync_last_attempt_at: now,
      sync_last_error: nil,
      sync_deferred_since: nil,
      sync_cancels_booking: action == :delete and event_data[:cancels_booking] == true
    }
    |> Map.merge(ownership_attrs(meeting, action))
    |> Map.merge(content_attrs(event_data))
    |> Map.merge(reminders_change_attrs(event_data))
    |> Map.merge(timing_attrs(event_data))
  end

  # Honoured on the same terms as the direct create
  # (`Providers.CaldavCommon.create_event/2`), so that both address the event
  # in the same collection.
  defp chosen_path(integration, event_data) do
    chosen = event_data[:calendar_id]

    integration
    |> ProviderCommon.caldav_writable_paths()
    |> Enum.find(&UriUtils.uri_safe_match?(&1, chosen))
  end

  # The row holds the reminders a change left, not whether it changed them,
  # and an empty list cannot say which: a row cached before the sync read
  # alarms holds none whatever its document says. So a change that carries
  # reminders marks the row, and the replay sends them even when it removed
  # every one (`OfflineQueue`). A change without them leaves the mark alone:
  # a rename queued behind a reminder edit that has not reached the server
  # yet must not hide it. A successful replay clears it
  # (`QueueQueries.mark_synced/3`).
  defp reminders_change_attrs(%{reminders: _reminders}), do: %{sync_reminders_changed: true}
  defp reminders_change_attrs(_event_data), do: %{}

  # A meeting's event is a booking, and an event the grid is creating is
  # Tymeslot's own, so both are marked. Any other grid write is about an
  # event the cache row already describes, and leaves the row's flag as it
  # is: marking an organiser's edit of somebody else's event would hide it
  # from the agenda for good (a sync never clears the flag) and grant its
  # replay the `:keep_local` force-write over the owner's own changes.
  defp ownership_attrs(%MeetingSchema{}, _action), do: %{created_by_tymeslot: true}
  defp ownership_attrs(_grid_target, :create), do: %{created_by_tymeslot: true}
  defp ownership_attrs(_grid_target, _action), do: %{}

  # Carried straight through when present. `status` and `transparency` are
  # converted rather than copied, and are dropped when nil because both columns
  # are NOT NULL with a database default — on a fresh insert the default is the
  # right answer, and on an existing row the stored value is.
  defp content_attrs(event_data) do
    @content_fields
    |> Enum.filter(&Map.has_key?(event_data, &1))
    |> Map.new(&{&1, event_data[&1]})
    |> put_converted(event_data, :status, &status_string/1)
    |> put_converted(event_data, :transparency, &transparency_string/1)
  end

  defp put_converted(attrs, event_data, key, converter) do
    case Map.get(event_data, key) do
      nil -> attrs
      value -> Map.put(attrs, key, converter.(value))
    end
  end

  # Timing is written as a set or not at all: `all_day` decides which pair of
  # columns means anything, so the four move together or a row ends up all-day
  # with a `start_at` or timed with a `start_date`.
  #
  # All three shapes the callers actually pass are accepted. `Date`s arrive
  # from an all-day edit and ISO-8601 strings from a payload that has been
  # through JSON; both used to fall through to "no timing at all", which left
  # the row permanently unsendable because `OfflineQueue.sendable_event_data/1`
  # refuses a row with no start or end. A start or an end that does not parse
  # (an unrecognised shape, a timed start with a date for its end) writes no
  # timing rather than nulling what the row already holds: the cache's other
  # writers refuse a half-timed row, and this one, which upserts the queue
  # row directly, must not make one either.
  defp timing_attrs(event_data) do
    case {parse_time(event_data[:start_time]), parse_time(event_data[:end_time])} do
      {{:ok, %Date{} = start_date}, {:ok, end_time}} ->
        %{
          all_day: true,
          start_date: start_date,
          end_date: as_date(end_time),
          start_at: nil,
          end_at: nil
        }

      {{:ok, %DateTime{} = start_at}, {:ok, %DateTime{} = end_at}} ->
        %{
          all_day: false,
          start_at: ensure_usec(start_at),
          end_at: ensure_usec(end_at),
          start_date: nil,
          end_date: nil
        }

      _no_usable_timing ->
        %{}
    end
  end

  defp as_date(%Date{} = date), do: date
  defp as_date(%DateTime{} = datetime), do: DateTime.to_date(datetime)

  defp parse_time(%DateTime{} = datetime), do: {:ok, datetime}
  defp parse_time(%Date{} = date), do: {:ok, date}

  defp parse_time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> {:ok, datetime}
      {:error, _reason} -> parse_iso_date(value)
    end
  end

  defp parse_time(_other), do: :error

  defp parse_iso_date(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> {:ok, date}
      {:error, _reason} -> :error
    end
  end

  defp sync_state_for(:create), do: "locally_created"
  defp sync_state_for(:update), do: "locally_modified"
  defp sync_state_for(:delete), do: "locally_deleted"

  # `event_data[:status]` carries the held-request marker
  # (`CalendarEventBuilder.build_event_data/1` sets `:tentative` for a
  # meeting still awaiting approval). Losing it here is what let a replayed
  # offline-queue write land as an ordinary confirmed event on the host's
  # calendar for a request nobody had approved yet.
  defp status_string(nil), do: "confirmed"
  defp status_string(status) when is_atom(status), do: Atom.to_string(status)
  defp status_string(status) when is_binary(status), do: status

  defp transparency_string(nil), do: "opaque"

  defp transparency_string(transparency) when is_atom(transparency),
    do: Atom.to_string(transparency)

  defp transparency_string(transparency) when is_binary(transparency), do: transparency

  # `event_data` is documented as the atom-keyed map `CalendarEventBuilder`
  # produces, but it can also arrive from a payload that has been through JSON
  # and so carries string keys. Answer the question once, here, rather than at
  # every read below.
  #
  # Only the key is moved, never invented: `Map.has_key?/2` is what decides
  # whether a column is written at all, so putting a nil under an absent atom
  # key would turn every omission back into a blanking write.
  @event_data_keys @content_fields ++ ~w(status transparency start_time end_time calendar_id)a

  defp normalize_event_data(event_data) when is_map(event_data) do
    Enum.reduce(@event_data_keys, event_data, fn key, acc ->
      with false <- Map.has_key?(acc, key),
           {:ok, value} <- Map.fetch(acc, Atom.to_string(key)) do
        Map.put(acc, key, value)
      else
        _already_atom_keyed_or_absent -> acc
      end
    end)
  end

  defp ensure_usec(%DateTime{microsecond: {_us, 6}} = dt), do: dt

  defp ensure_usec(%DateTime{} = dt) do
    {us, _precision} = dt.microsecond
    %{dt | microsecond: {us, 6}}
  end
end
