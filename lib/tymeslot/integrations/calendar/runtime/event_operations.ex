defmodule Tymeslot.Integrations.Calendar.Runtime.EventOperations do
  @moduledoc """
  Calendar event write operations (create, update, delete).

  Responsibilities:
  - Create calendar events with validation
  - Update existing events by UID
  - Delete events by UID
  - Context-aware routing (integration_id vs Meeting context)

  Failures surface as `{:error, type}`, where `type` is the provider's
  classification atom (`:not_found`, `:unauthorized`, `:rate_limited`, …).
  Callers dispatch on that atom — `CalendarEventSync` recreates a missing
  event, `CalendarEventWorker` maps it to a retry outcome — so a provider's
  `{:error, type, message}` is reduced to its type here and the message is
  logged rather than returned.

  A meeting's write its calendar has declined for good fails with
  `{:refused, reason}` where the provider has no `:refused` of its own (see
  `Tymeslot.Integrations.Calendar.PermanentRefusal`).
  """

  require Logger
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Metrics
  alias Tymeslot.Integrations.Calendar.CalDAV.BookingDocument
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Integrations.Calendar.Defaults
  alias Tymeslot.Integrations.Calendar.IntegrationLookup
  alias Tymeslot.Integrations.Calendar.PermanentRefusal
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.Providers.ProviderAdapter
  alias Tymeslot.Integrations.Calendar.Runtime.ClientManager
  alias Tymeslot.Integrations.Calendar.Shared.EventSearch
  alias Tymeslot.Integrations.Calendar.Utils.EventValidator
  alias Tymeslot.Integrations.Shared.FailureLevel
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.MeetingTypes.MeetingTypeSchema

  @type user_id :: pos_integer()
  @type integration_id :: pos_integer()
  @type event_uid :: String.t()
  @type event_data :: map()
  @type context ::
          user_id()
          | {integration_id(), user_id()}
          | MeetingSchema.t()
          | MeetingTypeSchema.t()
          | nil

  @doc """
  Creates a new event using the user's booking calendar.

  The success value is a `CreatedEvent`: the identifier the event is addressed
  by, plus whatever identity the provider gave away with it, namely its own id
  for the resource and, on CalDAV, the ETag the server assigned.

  A meeting's event refused as unauthorised fails with
  `{:unauthorized, sent_to}` (`t:WriteRefusal.sent_to/0`), since a meeting is
  not always written to the integration it recorded.
  """
  @spec create_event(event_data(), context()) ::
          {:ok, CreatedEvent.t()} | {:error, term()}
  def create_event(event_data, context) do
    Metrics.time_operation(:create_event, %{}, fn ->
      Logger.info("Creating new calendar event")

      with :ok <- validate_event(event_data),
           %{} = client <- ClientManager.booking_client(context) do
        client
        |> ProviderAdapter.create_event(event_data)
        |> log_create()
        |> name_refusing_calendar(client)
        |> mark_refusal(client, context)
      else
        nil ->
          Logger.error("Failed to create calendar event - no calendar client available",
            context: log_context(context)
          )

          {:error, :no_calendar_client}

        {:error, :invalid_event_data} = error ->
          Logger.error("Failed to create calendar event - the event data is invalid",
            context: log_context(context)
          )

          error

        {:error, _reason} = error ->
          log_create(error)
      end
    end)
  end

  defp log_create({:ok, _event} = result) do
    Logger.info("Successfully created calendar event")
    result
  end

  defp log_create({:error, type, reason}) do
    Logger.log(FailureLevel.of(type), "Failed to create calendar event",
      error_type: type,
      reason: LogFormat.reason(reason)
    )

    {:error, type}
  end

  defp log_create({:error, reason} = error) do
    Logger.log(FailureLevel.of(error), "Failed to create calendar event",
      reason: LogFormat.reason(reason)
    )

    error
  end

  # Only a meeting's client names where it writes.
  defp name_refusing_calendar({:error, :unauthorized}, %{sent_to: sent_to}),
    do: {:error, {:unauthorized, sent_to}}

  defp name_refusing_calendar(result, _client), do: result

  # Only a booking's write is judged: everything else that writes an event has
  # somebody watching it, who is told the provider's own reason.
  defp mark_refusal(result, client, %MeetingSchema{}),
    do: PermanentRefusal.mark(result, client.provider_type)

  defp mark_refusal(result, _client, _context), do: result

  @doc """
  Updates an existing event by UID.
  Accepts optional context (MeetingSchema, user_id, or {integration_id, user_id}) to use specific calendar.

  A meeting's own event on a CalDAV-family calendar is patched onto the
  document the sync cached for it rather than rebuilt from `event_data`, so
  what the organiser added to the event survives the update (see
  `CalDAV.BookingDocument`).
  """
  @spec update_event(event_uid(), event_data(), context() | {integration_id(), user_id()}) ::
          :ok
          | {:ok, %{optional(:document) => String.t(), optional(:tail) => map()}}
          | {:error, term()}
  def update_event(uid, event_data, context) do
    Metrics.time_operation(:update_event, %{uid: uid}, fn ->
      Logger.info("Updating calendar event", uid: uid)

      with %{} = client <- ClientManager.resolve_client(context),
           {:written, written} <-
             client
             |> write_update(uid, event_data, context)
             |> mark_refusal(client, context)
             |> written() do
        Logger.info("Successfully updated calendar event", uid: uid)
        written
      else
        nil ->
          Logger.error("No calendar integration found for update", context: log_context(context))
          {:error, :no_calendar_integration}

        {:error, type, reason} ->
          Logger.log(FailureLevel.of(type), "Failed to update calendar event",
            error_type: type,
            uid: uid,
            reason: LogFormat.reason(reason)
          )

          {:error, type}

        {:error, reason} = error ->
          Logger.log(FailureLevel.of(error), "Failed to update calendar event",
            uid: uid,
            reason: LogFormat.reason(reason)
          )

          error
      end
    end)
  end

  @doc """
  Deletes an event by UID.
  Accepts optional context (MeetingSchema, user_id, or {integration_id, user_id}) to use specific calendar.
  """
  @spec delete_event(event_uid(), context() | {integration_id(), user_id()}, keyword()) ::
          :ok | {:ok, %{document: String.t() | nil}} | {:error, term()}
  def delete_event(uid, context, opts) do
    Metrics.time_operation(:delete_event, %{uid: uid}, fn ->
      Logger.info("Deleting calendar event", uid: uid)

      with %{} = client <- ClientManager.resolve_client(context),
           {:deleted, deleted} <-
             client
             |> ProviderAdapter.delete_event(uid, name_booking_id(opts, client, uid, context))
             |> mark_refusal(client, context)
             |> deleted() do
        Logger.info("Successfully deleted calendar event", uid: uid)
        deleted
      else
        nil ->
          Logger.error("No calendar integration found for deletion",
            uid: uid,
            context: log_context(context)
          )

          {:error, :no_calendar_integration}

        {:error, type, reason} ->
          Logger.log(FailureLevel.of(type), "Failed to delete calendar event",
            error_type: type,
            uid: uid,
            reason: LogFormat.reason(reason)
          )

          {:error, type}

        {:error, reason} = error ->
          Logger.log(FailureLevel.of(error), "Failed to delete calendar event",
            uid: uid,
            reason: LogFormat.reason(reason)
          )

          error
      end
    end)
  end

  @doc """
  Fetches one event of the given calendar integration straight from its
  provider, bypassing the sync cache.

  Every calendar of the integration a client reaches is asked in turn, since
  the event may live in any of them. Those are the selected calendars the
  organiser can write to, and the booking calendar: a CalDAV calendar
  selected read-only is not asked
  (`ClientManager.writable_clients_for_integration/1`), so its refusal
  cannot leave the event's absence unproven. When every one of
  them says it does not exist, the provider looks for it in the account's
  other writable calendars, where the organiser may have moved it
  (`Provider.find_moved_event/2`). A cancelled event counts as none. The
  answer is `{:ok, events}` as soon as one finds it, `{:error, :not_found}`
  only when no writable calendar of the account has it, `{:error, :unsupported}` when the provider cannot fetch a
  single event, and any other error when it could not be told. An integration
  that is not the user's, or no longer active, is
  `{:error, :no_calendar_integration}`.

  For a meeting, its own event is fetched from the calendar a write to it goes
  to, and from no other: another one may hold a guest's copy. Only Outlook, whose
  ids do not name a calendar, looks further, for an event that has moved. In
  `event_ref`, only the href in `:provider_event_id` of a CalDAV event is used.
  """
  @spec fetch_event(map(), {integration_id(), user_id()} | MeetingSchema.t()) ::
          {:ok, list()} | {:error, :not_found} | {:error, term()}
  def fetch_event(event_ref, %MeetingSchema{calendar_integration_id: integration_id} = meeting)
      when is_integer(integration_id) do
    case ClientManager.resolve_client(meeting) do
      %{} = client -> fetch_booked(client, event_ref, meeting)
      nil -> {:error, :no_calendar_integration}
      {:error, _reason} = error -> error
    end
  end

  def fetch_event(_event_ref, %MeetingSchema{}), do: {:error, :no_calendar_integration}

  def fetch_event(event_ref, {integration_id, user_id})
      when is_integer(integration_id) and is_integer(user_id) do
    case IntegrationLookup.fetch_integration_for_user(integration_id, user_id) do
      {:ok, integration} ->
        event_ref = Map.put(event_ref, :calendar_integration_id, integration_id)
        clients = event_clients(integration)

        clients
        |> fetch_from_clients(event_ref)
        |> unless_moved(clients, event_ref)

      {:error, _reason} ->
        {:error, :no_calendar_integration}
    end
  end

  defp fetch_booked(client, event_ref, meeting) do
    if ProviderConfig.caldav_based?(client.provider_type) do
      fetch_document(client, event_ref, meeting)
    else
      ProviderAdapter.fetch_event(client, %{
        provider_event_id: meeting.provider_event_id,
        ical_uid: meeting.provider_event_ical_uid,
        calendar_id: meeting.calendar_path || Defaults.booking_calendar_id(client.client),
        calendar_integration_id: meeting.calendar_integration_id
      })
    end
  end

  # By its href where one is known, and under the name its UID gives it where
  # nothing is there, as `write_update/4` writes it.
  defp fetch_document(client, event_ref, meeting) do
    %{calendar_uid: uid, calendar_integration_id: integration_id} = meeting
    ref = %{uid: uid, calendar_integration_id: integration_id}

    case event_ref[:provider_event_id] || cached_href(integration_id, uid) do
      nil ->
        ProviderAdapter.fetch_event(client, ref)

      href ->
        with {:error, :not_found} <-
               ProviderAdapter.fetch_event(client, Map.put(ref, :provider_event_id, href)),
             do: ProviderAdapter.fetch_event(client, ref)
    end
  end

  defp cached_href(integration_id, uid) do
    case ProviderCalendarEventQueries.get_by_uid(integration_id, uid) do
      {:ok, cached} -> cached.provider_event_id
      {:error, :not_found} -> nil
    end
  end

  # One client per writable calendar the integration reaches, plus the booking
  # calendar Tymeslot writes new events to, which need not be among the
  # selected ones.
  defp event_clients(integration) do
    booking = ClientManager.get_client_by_integration_id(integration.id, integration.user_id)

    Enum.uniq(ClientManager.writable_clients_for_integration(integration) ++ List.wrap(booking))
  end

  defp fetch_from_clients([], _event_ref), do: {:error, :no_calendar_client}

  defp fetch_from_clients(clients, event_ref),
    do: EventSearch.first_found(clients, &ProviderAdapter.fetch_event(&1, event_ref))

  # Every client belongs to the same account, so any one of them can search it.
  defp unless_moved({:error, :not_found}, [client | _rest], event_ref),
    do: ProviderAdapter.find_moved_event(client, event_ref)

  defp unless_moved(result, _clients, _event_ref), do: result

  # --- Private Helpers ---

  # The cached href is where the event lived at the last sync. If nothing is
  # there any more (the organiser moved it, or it was recreated elsewhere
  # since), the plain write addresses the event by its UID in the booking
  # calendar, exactly as it would have without a cache, and its own
  # `:not_found` is what lets `CalendarEventSync` recreate a deleted event.
  defp write_update(client, uid, event_data, context) do
    event_data =
      event_data |> as_booking(context) |> name_booking_id(client, uid, context)

    case BookingDocument.for_update(client, uid, event_data, context) do
      {:ok, patched} ->
        case ProviderAdapter.update_event(client, uid, patched) do
          {:error, :not_found} -> ProviderAdapter.update_event(client, uid, event_data)
          result -> result
        end

      :none ->
        ProviderAdapter.update_event(client, uid, event_data)
    end
  end

  # The calendar grid changes the event it has just shown. A booking's may have
  # been moved or deleted long since, which Google's answer to the write does
  # not tell (`Google.Provider.call_update_event/3`).
  defp as_booking(event_data, %MeetingSchema{}), do: Map.put(event_data, :only_standing, true)
  defp as_booking(event_data, _context), do: event_data

  # A booking hands over whichever identifier it has as the uid. Where that is the
  # id its provider gave the event, it is named as one, so that it is not taken
  # for a UID to derive an id from (`Google.Provider`). A CalDAV event's
  # `:provider_event_id` is its href, which a booking never holds.
  defp name_booking_id(fields, client, uid, %MeetingSchema{provider_event_id: uid})
       when is_binary(uid) and uid != "" do
    if ProviderConfig.caldav_based?(client.provider_type),
      do: fields,
      else: put_in(fields[:provider_event_id], uid)
  end

  defp name_booking_id(fields, _client, _uid, _context), do: fields

  # A whole event is written with `:ok`; one CalDAV occurrence of a series
  # with the document the series now lives in; a Google/Outlook split (the
  # occurrence detached into its own event, the rest of the series re-created
  # after it) with the document the tail now lives in.
  defp written(:ok), do: {:written, :ok}
  defp written({:ok, %{document: _document}} = occurrence), do: {:written, occurrence}
  defp written({:ok, %{tail: _tail}} = split), do: {:written, split}
  defp written(error), do: error

  # A whole event goes with `:ok`; one CalDAV occurrence of a series with the
  # document the rest of the series now lives in, which the caller needs to
  # refresh its cache.
  defp deleted(:ok), do: {:deleted, :ok}
  defp deleted({:ok, %{document: _document}} = occurrence), do: {:deleted, occurrence}
  defp deleted(error), do: error

  defp validate_event(event_data) do
    case EventValidator.validate(event_data) do
      {:ok, _result} -> :ok
      {:error, _cs} -> {:error, :invalid_event_data}
    end
  end

  defp log_context(%MeetingSchema{} = meeting) do
    [
      meeting_id: meeting.id,
      organizer_user_id: meeting.organizer_user_id,
      meeting_type_id: meeting.meeting_type_id
    ]
  end

  defp log_context(%MeetingTypeSchema{} = meeting_type) do
    [meeting_type_id: meeting_type.id, user_id: meeting_type.user_id]
  end

  defp log_context(user_id) when is_integer(user_id), do: [user_id: user_id]
  defp log_context(_arg), do: []
end
