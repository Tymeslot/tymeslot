defmodule Tymeslot.Integrations.Calendar.Google.Provider do
  @moduledoc """
  Google Calendar provider implementation.

  This provider integrates with Google Calendar API using OAuth 2.0
  to fetch calendar events for availability calculation.
  """

  use Tymeslot.Integrations.Calendar.Providers.OAuthBase,
    provider_name: "google",
    display_name: "Google Calendar",
    base_url: "https://www.googleapis.com/calendar/v3"

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Defaults
  alias Tymeslot.Integrations.Calendar.Google.BookedEvent
  alias Tymeslot.Integrations.Calendar.Google.ConferenceData
  alias Tymeslot.Integrations.Calendar.Google.EventMapper
  alias Tymeslot.Integrations.Calendar.Google.EventNormaliser
  alias Tymeslot.Integrations.Calendar.Google.KeyedCreate
  alias Tymeslot.Integrations.Calendar.Google.SeriesExceptions
  alias Tymeslot.Integrations.Calendar.Google.SeriesPatch
  alias Tymeslot.Integrations.Calendar.Google.SeriesSplit
  alias Tymeslot.Integrations.Calendar.Google.WritableCalendars
  alias Tymeslot.Integrations.Calendar.Providers.OAuthProvider
  alias Tymeslot.Integrations.Calendar.Recurrence.SeriesSplit, as: RecurrenceSplit
  alias Tymeslot.Integrations.Calendar.Shared.{ErrorHandler, EventSearch, ProviderCommon}
  alias Tymeslot.Integrations.Calendar.Shared.FetchAggregate.Outcome
  alias Tymeslot.Integrations.Calendar.Shared.MultiCalendarFetch

  require Logger

  @typep converted_event :: %{
           required(:uid) => String.t() | nil,
           required(:ical_uid) => String.t() | nil,
           required(:summary) => String.t() | nil,
           required(:description) => String.t() | nil,
           required(:location) => String.t() | nil,
           required(:all_day) => boolean(),
           required(:start_time) => DateTime.t() | Date.t() | nil,
           required(:end_time) => DateTime.t() | Date.t() | nil,
           required(:status) => String.t() | nil,
           required(:transparency) => String.t() | nil,
           required(:meet_url) => String.t() | nil
         }

  # Scopes that grant write access to calendar events. Required for Google Meet
  # creation via calendar.v3.Events.Insert. `calendar.readonly` and
  # `calendar.events.readonly` are intentionally excluded.
  @calendar_write_scopes MapSet.new([
                           "https://www.googleapis.com/auth/calendar",
                           "https://www.googleapis.com/auth/calendar.events"
                         ])

  @doc """
  Returns true when the integration's stored scope lacks any write-capable
  calendar scope. Read-only and absent scopes both qualify.
  """
  @spec needs_scope_upgrade?(term()) :: boolean()
  def needs_scope_upgrade?(%CalendarIntegrationSchema{oauth_scope: scope})
      when is_binary(scope) do
    not has_calendar_write_scope?(scope)
  end

  def needs_scope_upgrade?(_integration), do: false

  @doc """
  Returns true when the given OAuth scope string grants calendar event write
  access. Exposed for the OAuth callback to validate freshly returned tokens
  before persisting an integration.
  """
  @spec has_calendar_write_scope?(String.t() | nil) :: boolean()
  def has_calendar_write_scope?(scope) when is_binary(scope) do
    granted = scope |> String.split(" ", trim: true) |> MapSet.new()
    not MapSet.disjoint?(@calendar_write_scopes, granted)
  end

  def has_calendar_write_scope?(_scope), do: false

  # Required callbacks for OAuth base

  @impl OAuthProvider
  @spec validate_oauth_scope(map()) :: :ok | {:error, String.t()}
  def validate_oauth_scope(config) do
    case Map.get(config, :oauth_scope) do
      scope when is_binary(scope) ->
        if has_calendar_write_scope?(scope) do
          :ok
        else
          {:error,
           "OAuth scope must grant calendar write access (calendar.readonly is not sufficient)"}
        end

      _other ->
        {:error, "Invalid oauth_scope format"}
    end
  end

  # --- Provider behaviour ---

  @impl Tymeslot.Integrations.Calendar.Provider
  def normalise_events(raw_events, context) do
    EventNormaliser.normalise_events(raw_events, context)
  end

  # --- Legacy conversion (used by OAuthBase get_events / create_event / update_event) ---

  @impl Tymeslot.Integrations.Calendar.Provider
  @spec convert_events(list(map())) :: list(converted_event())
  def convert_events(google_events) do
    Enum.map(google_events, &convert_event/1)
  end

  @impl OAuthProvider
  @spec convert_event(map()) :: converted_event()
  def convert_event(google_event) do
    %{
      uid: google_event["id"],
      # The key sync caches the event under (`EventNormaliser`), which Google
      # assigns itself: it is not derived from the id, even one Tymeslot chose.
      ical_uid: google_event["iCalUID"],
      summary: google_event["summary"],
      description: google_event["description"],
      location: google_event["location"],
      all_day: all_day_google_event?(google_event),
      start_time: event_time(google_event, "start"),
      end_time: event_time(google_event, "end"),
      status: EventNormaliser.effective_status(google_event),
      transparency: google_event["transparency"],
      meet_url: ConferenceData.meet_url_from_google_event(google_event)
    }
  end

  @impl OAuthProvider
  @spec get_calendar_api_module() :: module()
  def get_calendar_api_module, do: api_module()

  @impl OAuthProvider
  @spec call_list_events(CalendarIntegrationSchema.t(), DateTime.t(), DateTime.t()) ::
          {:ok, list(map())} | {:error, Outcome.t()} | {:error, atom(), String.t()}
  def call_list_events(integration, start_time, end_time) do
    MultiCalendarFetch.list_events_with_selection(
      integration,
      start_time,
      end_time,
      api_module()
    )
  end

  @impl OAuthProvider
  @spec call_create_event(CalendarIntegrationSchema.t(), map()) :: KeyedCreate.result()
  def call_create_event(integration, event_attrs) do
    calendar_id =
      event_attrs[:calendar_id] || Defaults.booking_calendar_id(integration)

    KeyedCreate.create_event(api_module(), integration, calendar_id, event_attrs)
  end

  @doc """
  Writes `event_attrs` to the event, addressed by the Google event id in
  `:provider_event_id`, and without one by the id Tymeslot creates an event
  of the UID `event_id` under.

  An `:occurrence` of scope `:all` in `event_attrs` (see
  `Recurrence.SeriesMove.edit/0`, naming the series in `:master_id`) edits
  every occurrence of a recurring event instead: the master is read, and
  patched with only what the edit changes (`Google.SeriesPatch`). One of
  scope `:following`, with the occurrence's original start in `:slot`,
  splits the series there (`Google.SeriesSplit`): the following occurrences
  are inserted as a new series, which takes the edit, then the master is
  ended before them, and if that fails the new series is deleted again. The
  occurrences from the split on that were edited or cancelled on their own
  are read before anything is written, and carried to the new series once
  the split is (`Google.SeriesExceptions`); one that cannot be carried is
  logged, and does not fail the split. The answer is then
  `{:ok, %{tail: %{uid: uid, id: id}}}`, the new series' `iCalUID` and id;
  an edit of the first occurrence is written as one of every occurrence. A
  refusal of the edit is answered before anything is written.

  With `only_standing: true`, as for a booking, the event is read first, and
  is `:not_found` when it is cancelled. Google keeps a deleted event, and leaves
  one behind in a calendar it was moved out of, as a cancelled event that can
  be restored: the write could bring that one back while the booking's stands
  in another calendar.
  """
  @impl OAuthProvider
  @spec call_update_event(CalendarIntegrationSchema.t(), String.t(), map()) ::
          {:ok, map()} | {:error, atom(), String.t()} | {:error, term()}
  def call_update_event(integration, _event_id, %{occurrence: %{scope: scope} = edit} = attrs)
      when scope in [:all, :following] do
    calendar_id = attrs[:calendar_id] || Defaults.booking_calendar_id(integration)

    with {:ok, master} <- api_module().get_event(integration, calendar_id, edit.master_id) do
      if scope == :all,
        do: patch_series(integration, calendar_id, master, edit),
        else: split_series(integration, calendar_id, master, edit)
    end
  end

  def call_update_event(integration, event_id, %{colour_only: true} = event_attrs) do
    calendar_id =
      event_attrs[:calendar_id] || Defaults.booking_calendar_id(integration)

    google_id = google_id(event_id, event_attrs[:provider_event_id])
    api_module().patch_event_colour(integration, calendar_id, google_id, event_attrs[:colour])
  end

  def call_update_event(integration, event_id, event_attrs) do
    calendar_id =
      event_attrs[:calendar_id] || Defaults.booking_calendar_id(integration)

    google_id = google_id(event_id, event_attrs[:provider_event_id])

    with :ok <- confirm_standing(integration, calendar_id, google_id, event_attrs),
         do: api_module().update_event(integration, calendar_id, google_id, event_attrs)
  end

  # An id Google gave is opaque, and not always of the form it asks of the ids
  # it is given (an imported event's begins with an underscore), so it is used
  # as it is. Only a UID is turned into the id Tymeslot creates its event under.
  defp google_id(_uid, provider_event_id)
       when is_binary(provider_event_id) and provider_event_id != "",
       do: provider_event_id

  defp google_id(uid, _unknown), do: EventMapper.uuid_to_google_event_id(uid)

  defp confirm_standing(integration, calendar_id, event_id, %{only_standing: true}) do
    case BookedEvent.in_calendar(integration, calendar_id, event_id) do
      {:ok, _event} -> :ok
      {:error, :not_found} -> {:error, :not_found, "No such event stands in the calendar"}
      failure -> failure
    end
  end

  defp confirm_standing(_integration, _calendar_id, _event_id, _event_attrs), do: :ok

  defp patch_series(integration, calendar_id, master, edit) do
    with {:ok, body} <- SeriesPatch.build(master, edit) do
      if body == %{},
        do: {:ok, master},
        else: api_module().patch_event(integration, calendar_id, edit.master_id, body)
    end
  end

  defp split_series(integration, calendar_id, master, edit) do
    case SeriesSplit.build(master, edit) do
      {:ok, %{tail: tail, head: head}} ->
        api = api_module()

        with {:ok, carries} <- SeriesExceptions.plan(api, integration, calendar_id, master, edit),
             {:ok, created} <-
               RecurrenceSplit.write(
                 fn -> api.insert_event(integration, calendar_id, tail) end,
                 fn -> api.patch_event(integration, calendar_id, edit.master_id, head) end,
                 &api.delete_event(integration, calendar_id, &1["id"])
               ) do
          SeriesExceptions.carry(api, integration, calendar_id, master, created["id"], carries)
          {:ok, %{tail: %{uid: created["iCalUID"], id: created["id"]}}}
        end

      :first_occurrence ->
        patch_series(integration, calendar_id, master, edit)

      error ->
        error
    end
  end

  @doc """
  Fetches one event by the Google event id in `provider_event_id`, from the
  calendar in `calendar_id`. Google addresses an event only within its
  calendar, so without both the event cannot be looked up.
  """
  @impl Tymeslot.Integrations.Calendar.Provider
  def fetch_event(integration, %{provider_event_id: event_id, calendar_id: calendar_id} = ref)
      when is_binary(event_id) and event_id != "" and is_binary(calendar_id) and calendar_id != "" do
    case api_module().get_event(integration, calendar_id, event_id) do
      {:ok, %{"status" => "cancelled"}} ->
        {:error, :not_found}

      {:ok, raw} ->
        EventNormaliser.normalise_events([raw], fetch_context(ref, calendar_id))

      {:error, type, _message} when type in [:not_found, :gone] ->
        {:error, :not_found}

      {:error, type, _message} ->
        {:error, type}

      {:error, _reason} = error ->
        error
    end
  end

  def fetch_event(_integration, _ref), do: {:error, :unaddressable}

  @doc """
  Looks for an event in the account's other calendars, by the same Google
  event id: Google keeps an event's id, a recurring event's included, when it
  moves to another calendar. Only the calendars the organiser can write to
  are asked (`Google.WritableCalendars`).
  """
  @impl Tymeslot.Integrations.Calendar.Provider
  def find_moved_event(integration, %{calendar_id: calendar_id} = ref)
      when is_binary(calendar_id) and calendar_id != "" do
    case WritableCalendars.list(integration) do
      {:ok, calendars} ->
        calendars
        |> WritableCalendars.ids_except([calendar_id])
        |> EventSearch.first_found(&fetch_event(integration, %{ref | calendar_id: &1}))

      {:error, type, _message} ->
        {:error, type}

      {:error, _reason} = error ->
        error
    end
  end

  def find_moved_event(_integration, _ref), do: {:error, :unaddressable}

  defp fetch_context(ref, calendar_id),
    do: %{
      calendar_integration_id: Map.get(ref, :calendar_integration_id),
      provider_calendar_id: calendar_id,
      synced_at: DateTime.utc_now()
    }

  @impl OAuthProvider
  @spec call_delete_event(CalendarIntegrationSchema.t(), String.t(), keyword()) ::
          {:ok, term()} | {:error, atom(), String.t()}
  def call_delete_event(integration, event_id, opts) do
    # The calendar the event is on, exactly as create and update already read
    # it. Falling straight to the default booking calendar addressed the wrong
    # resource for every event on a secondary calendar, which Google answers
    # with a 404.
    calendar_id =
      opts[:calendar_id] || Defaults.booking_calendar_id(integration)

    google_id = google_id(event_id, opts[:provider_event_id])

    KeyedCreate.delete_event(
      api_module(),
      integration,
      calendar_id,
      google_id,
      opts[:creation_key]
    )
  end

  @doc """
  Discovers all available calendars for the authenticated Google account.
  """
  @impl Tymeslot.Integrations.Calendar.Provider
  @spec discover_calendars(CalendarIntegrationSchema.t()) ::
          {:ok, [CalendarEntry.t()]} | {:error, term()}
  def discover_calendars(integration) do
    ProviderCommon.discover_calendars(
      integration,
      fn int -> api_module().list_calendars(int) end,
      &format_calendar/1
    )
  end

  @impl Tymeslot.Integrations.Calendar.Provider
  def discover_calendars_for_integration(integration), do: discover_calendars(integration)

  @impl Tymeslot.Integrations.Calendar.Provider
  def build_client_configs(integration), do: [integration]

  @impl Tymeslot.Integrations.Calendar.Provider
  def build_booking_client_config(integration), do: integration

  @doc """
  Tests the connection to Google Calendar API.
  Makes a simple API call to verify OAuth token validity and API accessibility.
  """
  @impl Tymeslot.Integrations.Calendar.Provider
  @spec perform_connection_test(CalendarIntegrationSchema.t()) ::
          {:ok, String.t()} | {:error, term()}
  def perform_connection_test(integration) do
    case api_module().list_primary_events(
           integration,
           DateTime.utc_now(),
           DateTime.add(DateTime.utc_now(), 1, :day)
         ) do
      {:ok, _events} ->
        {:ok, dgettext("integrations_calendar", "Google Calendar connection successful")}

      {:error, :unauthorized, message} ->
        {:error, ProviderCommon.unauthorized_reason(message)}

      # A reason the health check acts on, so it stays a reason.
      {:error, :oauth_client_rejected, _message} ->
        {:error, :oauth_client_rejected}

      {:error, :rate_limited, _message} ->
        {:error, dgettext("integrations_calendar", "Rate limited - please try again later")}

      {:error, _type, reason} ->
        message = ErrorHandler.sanitize_error_message(reason, :google)

        {:error, message}
    end
  end

  # Private helper functions

  defp api_module, do: Config.google_calendar_api_module()

  defp all_day_google_event?(%{"start" => %{"date" => _date}}), do: true
  defp all_day_google_event?(_other), do: false

  # A time Google sent but that does not parse is read as missing, like an
  # absent one, and logged: the field only, never the event's content. Nor
  # its id: for an event this application created, Google's id is derived
  # from the meeting uid, which authorises cancelling the booking.
  defp event_time(google_event, field) do
    case parse_datetime(google_event[field]) do
      {:error, reason} ->
        Logger.warning("Could not parse a calendar event time",
          provider: :google,
          field: field,
          reason: reason
        )

        nil

      time ->
        time
    end
  end

  defp parse_datetime(%{"dateTime" => datetime_str}) do
    case DateTime.from_iso8601(datetime_str) do
      {:ok, datetime, _offset} -> datetime
      {:error, reason} -> {:error, reason}
    end
  end

  defp parse_datetime(%{"date" => date_str}) do
    case Date.from_iso8601(date_str) do
      {:ok, date} -> date
      {:error, reason} -> {:error, reason}
    end
  end

  defp parse_datetime(_other), do: nil

  defp format_calendar(cal) do
    %{
      id: cal["id"],
      name: cal["summary"] || cal["id"],
      description: cal["description"],
      primary: cal["primary"] || false,
      selected: cal["primary"] || false,
      access_role: cal["accessRole"],
      read_only: WritableCalendars.read_only?(cal["accessRole"]),
      blocks_availability: not informational_calendar?(cal["id"]),
      free_busy_only: cal["accessRole"] == "freeBusyReader",
      color: cal["backgroundColor"]
    }
    |> CalendarEntry.normalize()
    |> CalendarEntry.with_defaults()
  end

  # Calendars Google generates rather than the owner keeps: public holidays,
  # contacts' birthdays, week numbers. Their entries are all-day markers, not
  # busy time, so they are shown but do not block until the owner says so.
  @informational_suffixes ~w(#holiday@group.v.calendar.google.com
                             #contacts@group.v.calendar.google.com
                             #weeknum@group.v.calendar.google.com)

  defp informational_calendar?(id) when is_binary(id),
    do: String.ends_with?(id, @informational_suffixes)

  defp informational_calendar?(_id), do: false
end
