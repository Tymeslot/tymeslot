defmodule Tymeslot.Integrations.Calendar.Google.CalendarAPI do
  @moduledoc """
  Google Calendar API client using direct HTTP calls.
  Handles authentication, token refresh, and calendar CRUD operations.

  Google's own notifications are suppressed on every write (`sendUpdates=none`),
  because Tymeslot sends its own: without it a create, update or delete would
  mail each attendee a second notice, a cancellation on delete.
  """

  @behaviour Tymeslot.Integrations.Calendar.Google.CalendarAPIBehaviour

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Integrations.Calendar.Defaults
  alias Tymeslot.Integrations.Calendar.EventColour
  alias Tymeslot.Integrations.Calendar.Google.ApiStatus
  alias Tymeslot.Integrations.Calendar.Google.CalendarAPIBehaviour
  alias Tymeslot.Integrations.Calendar.Google.EventListing
  alias Tymeslot.Integrations.Calendar.Google.EventMapper
  alias Tymeslot.Integrations.Calendar.Google.PushChannel
  alias Tymeslot.Integrations.Calendar.HTTP
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.Tokens
  alias Tymeslot.Integrations.Shared.ApiResponse
  alias Tymeslot.Integrations.Shared.GoogleConfig
  alias Tymeslot.Integrations.Shared.OAuth.Refresh
  alias Tymeslot.Integrations.Shared.OAuth.TokenEndpoint

  @base_url "https://www.googleapis.com/calendar/v3"

  # The largest page Google serves, and how many of them are read before the
  # list is refused as endless.
  @calendar_list_page_size 250
  @max_calendar_list_pages 20

  @type calendar_event :: %{
          id: String.t(),
          summary: String.t() | nil,
          description: String.t() | nil,
          location: String.t() | nil,
          start: map(),
          end: map(),
          status: String.t() | nil
        }

  @type api_error :: CalendarAPIBehaviour.api_error()

  @doc """
  Lists all accessible calendars for the authenticated user, every page of
  the list. A page that fails fails the whole read: a calendar missing from
  the list is taken for deleted and deselected.
  """
  @impl CalendarAPIBehaviour
  @spec list_calendars(CalendarIntegrationSchema.t()) :: {:ok, [map()]} | api_error()
  def list_calendars(%CalendarIntegrationSchema{} = integration) do
    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      calendar_list_page(token, nil, [], 1)
    end)
  end

  defp calendar_list_page(_token, _page_token, _acc, page) when page > @max_calendar_list_pages,
    do: {:error, :too_many_pages, "Calendar list exceeded #{@max_calendar_list_pages} pages"}

  defp calendar_list_page(token, page_token, acc, page) do
    params = %{"maxResults" => Integer.to_string(@calendar_list_page_size)}
    params = if page_token, do: Map.put(params, "pageToken", page_token), else: params

    with {:ok, response} <- make_request(:get, "/users/me/calendarList", token, params) do
      acc = [response["items"] || [] | acc]

      case response["nextPageToken"] do
        nil -> {:ok, acc |> Enum.reverse() |> Enum.concat()}
        next_page -> calendar_list_page(token, next_page, acc, page + 1)
      end
    end
  end

  @doc """
  Lists events for a specific calendar within a date range, every page of
  it: `{:ok, events}` is the whole window, never a truncated first page, so
  the sync may take an event's absence from it as the event's deletion.
  """
  @impl CalendarAPIBehaviour
  @spec list_events(CalendarIntegrationSchema.t(), String.t(), DateTime.t(), DateTime.t()) ::
          {:ok, [calendar_event()]} | api_error()
  def list_events(%CalendarIntegrationSchema{} = integration, calendar_id, start_time, end_time) do
    params = %{
      "timeMin" => DateTime.to_iso8601(start_time),
      "timeMax" => DateTime.to_iso8601(end_time),
      "singleEvents" => "true",
      "orderBy" => "startTime"
    }

    # Outside the circuit breaker, as this read has always been: its live
    # callers (availability, the connection test) handle no
    # `{:error, :circuit_open}`.
    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      with {:ok, %{events: events}} <-
             EventListing.fetch_all(token, calendar_id, params, breaker: false),
           do: {:ok, events}
    end)
  end

  @doc """
  Lists events for the primary calendar within a date range.
  """
  @impl CalendarAPIBehaviour
  @spec list_primary_events(CalendarIntegrationSchema.t(), DateTime.t(), DateTime.t()) ::
          {:ok, [calendar_event()]} | api_error()
  def list_primary_events(%CalendarIntegrationSchema{} = integration, start_time, end_time) do
    list_events(integration, "primary", start_time, end_time)
  end

  @doc """
  Creates a new event in the specified calendar.

  When `conferenceData` was attached to the request and the initial response
  carries a pending `createRequest` (Google's async Meet provisioning), a
  single follow-up GET is issued to retrieve the populated `entryPoints`. If
  the second response is still pending the original response is returned as-is
  and the caller handles the missing URL.

  `{:error, :already_exists, message}` when the calendar has an event under the
  id already, a deleted one included.
  """
  @impl CalendarAPIBehaviour
  @spec create_event(CalendarIntegrationSchema.t(), String.t(), map()) ::
          {:ok, calendar_event()} | api_error()
  def create_event(%CalendarIntegrationSchema{} = integration, calendar_id, event_data) do
    body =
      event_data
      |> EventMapper.format_new_event_data()
      |> EventMapper.put_provenance(event_data)

    params = write_params(event_data)
    conference_requested? = EventMapper.requires_conference_data_version?(event_data)

    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      with {:ok, created} <-
             make_request_with_body(:post, events_path(calendar_id), token, body,
               params: params,
               response_handler: &handle_create_response(&1, events_path(calendar_id))
             ) do
        if conference_requested? and conference_pending?(created) do
          event_id = created["id"]
          fetch_event_once(token, calendar_id, event_id, created)
        else
          {:ok, created}
        end
      end
    end)
  end

  # Issues a single GET for the event and returns the fresh response when
  # `entryPoints` are now populated, otherwise falls back to `fallback`.
  defp fetch_event_once(token, calendar_id, event_id, fallback) do
    case make_request(:get, event_path(calendar_id, event_id), token) do
      {:ok, refreshed} -> {:ok, refreshed}
      {:error, _type, _msg} -> {:ok, fallback}
    end
  end

  # Returns true when the Google response signals that Meet provisioning is
  # still in-flight: `createRequest` present AND `entryPoints` absent/empty.
  defp conference_pending?(event) do
    create_request = get_in(event, ["conferenceData", "createRequest"])
    entry_points = get_in(event, ["conferenceData", "entryPoints"])

    not is_nil(create_request) and
      (is_nil(entry_points) or entry_points == [] or
         get_in(create_request, ["status", "statusCode"]) == "pending")
  end

  # Conference data is ignored on a write without `conferenceDataVersion=1`,
  # which is what keeps an ordinary edit's `PUT` from touching the event's
  # conference. Only a write that carries a conference change sends it.
  defp write_params(event_data) do
    base = %{"sendUpdates" => "none"}

    if EventMapper.requires_conference_data_version?(event_data) do
      Map.put(base, "conferenceDataVersion", "1")
    else
      base
    end
  end

  @doc """
  Updates an existing event in the specified calendar.

  The event's conference is left as it is unless `event_data` carries a
  conference change (`:conference_data`): a `createRequest` gives the event a
  new Meet conference, and `ConferenceData.remove/0` takes it off. Either is
  sent with `conferenceDataVersion=1`.
  """
  @impl CalendarAPIBehaviour
  @spec update_event(CalendarIntegrationSchema.t(), String.t(), String.t(), map()) ::
          {:ok, calendar_event()} | api_error()
  def update_event(%CalendarIntegrationSchema{} = integration, calendar_id, event_id, event_data) do
    body =
      event_data
      |> EventMapper.format_event_data()
      |> EventMapper.carry_unmodelled_fields(event_data)
      |> EventMapper.put_provenance(event_data)

    google_event_id = EventMapper.uuid_to_google_event_id(event_id)

    # The id mapped from the UID is not the event's own when the event was
    # created under another (`Google.KeyedCreate`).
    body = Map.replace(body, "id", google_event_id)

    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      make_request_with_body(
        :put,
        event_path(calendar_id, google_event_id),
        token,
        body,
        params: write_params(event_data)
      )
    end)
  end

  @doc """
  Patches only the event's `colorId` — used by the colour write-back path so
  recurrence/attendees/reminders/conference data already on the event are
  never touched. Uses `PATCH` (not `PUT`), which Google only applies to the
  fields present in the request body.

  A `nil` colour sends `colorId: null`, which gives the event its calendar's
  colour again. Returns `:ok` without making a request when `colour` does not
  map to a known Google `colorId` (see `EventColour.google_color_id/1`):
  nothing to patch, matching the outbound-mapper convention of leaving
  Google's default colour untouched for unrecognised values.
  """
  @impl CalendarAPIBehaviour
  @spec patch_event_colour(
          CalendarIntegrationSchema.t(),
          String.t(),
          String.t(),
          String.t() | nil
        ) ::
          {:ok, calendar_event()} | :ok | api_error()
  def patch_event_colour(
        %CalendarIntegrationSchema{} = integration,
        calendar_id,
        event_id,
        colour
      ) do
    case colour_patch(colour) do
      nil ->
        :ok

      color_id ->
        google_event_id = EventMapper.uuid_to_google_event_id(event_id)

        Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
          make_request_with_body(
            :patch,
            event_path(calendar_id, google_event_id),
            token,
            %{"colorId" => color_id(color_id)},
            params: %{"sendUpdates" => "none"}
          )
        end)
    end
  end

  @doc """
  Patches `event_id` with `body`, a Google event body carrying only the keys
  to change: Google applies a `PATCH` to the fields present and leaves every
  other one as it is, where `update_event/4`'s `PUT` replaces the event.
  """
  @impl CalendarAPIBehaviour
  @spec patch_event(CalendarIntegrationSchema.t(), String.t(), String.t(), map()) ::
          {:ok, calendar_event()} | api_error()
  def patch_event(%CalendarIntegrationSchema{} = integration, calendar_id, event_id, body) do
    google_event_id = EventMapper.uuid_to_google_event_id(event_id)

    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      make_request_with_body(
        :patch,
        event_path(calendar_id, google_event_id),
        token,
        body,
        params: %{"sendUpdates" => "none"}
      )
    end)
  end

  @doc """
  Inserts `body`, a Google event body written as it is, into `calendar_id`.
  Unlike `create_event/3`, nothing is mapped or added. A body carrying
  `conferenceData` is sent with `conferenceDataVersion=1`, which copies the
  conference it names (and would make a new one only for a `createRequest`).
  """
  @impl CalendarAPIBehaviour
  @spec insert_event(CalendarIntegrationSchema.t(), String.t(), map()) ::
          {:ok, calendar_event()} | api_error()
  def insert_event(%CalendarIntegrationSchema{} = integration, calendar_id, body) do
    params =
      if Map.has_key?(body, "conferenceData"),
        do: %{"sendUpdates" => "none", "conferenceDataVersion" => "1"},
        else: %{"sendUpdates" => "none"}

    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      make_request_with_body(:post, events_path(calendar_id), token, body, params: params)
    end)
  end

  @doc """
  Fetches one event of the specified calendar by its Google event id.

  A deleted event answers 404, or 410 once Google has purged it; one deleted
  recently can still come back with `"status" => "cancelled"`.
  """
  @impl CalendarAPIBehaviour
  @spec get_event(CalendarIntegrationSchema.t(), String.t(), String.t()) ::
          {:ok, calendar_event()} | api_error()
  def get_event(%CalendarIntegrationSchema{} = integration, calendar_id, event_id) do
    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      google_event_id = EventMapper.uuid_to_google_event_id(event_id)
      make_request(:get, event_path(calendar_id, google_event_id), token)
    end)
  end

  @doc """
  The recurring event `master_id` in `calendar_id`, with only what its repeat
  rule is read from: its recurrence lines and first start. Through the
  circuit breaker, which counts only failures that say Google is unwell, so
  a master that is gone (404, 410) does not trip it; an open breaker answers
  `{:error, :circuit_open}`.
  """
  @impl CalendarAPIBehaviour
  @spec get_series_master(CalendarIntegrationSchema.t(), String.t(), String.t()) ::
          {:ok, map()} | api_error() | {:error, term()}
  def get_series_master(%CalendarIntegrationSchema{} = integration, calendar_id, master_id) do
    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      CalendarCircuitBreaker.call(:google, fn ->
        make_request(:get, event_path(calendar_id, master_id), token, %{
          "fields" => "id,recurrence,start"
        })
      end)
    end)
  end

  @doc """
  Lists every instance of the recurring event `master_id` in `calendar_id`
  within a date range (`events.instances`), every page of it, so the sync
  may take an instance's absence from it as the instance's removal. Only
  instances that exist are returned: cancelled ones are left out.
  """
  @impl CalendarAPIBehaviour
  @spec list_instances(
          CalendarIntegrationSchema.t(),
          String.t(),
          String.t(),
          DateTime.t(),
          DateTime.t()
        ) :: {:ok, [calendar_event()]} | {:error, :circuit_open} | api_error()
  def list_instances(integration, calendar_id, master_id, start_time, end_time) do
    params = %{
      "timeMin" => DateTime.to_iso8601(start_time),
      "timeMax" => DateTime.to_iso8601(end_time)
    }

    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      with {:ok, %{events: events}} <-
             EventListing.fetch_all(token, calendar_id, params, instances_of: master_id),
           do: {:ok, events}
    end)
  end

  @doc """
  Lists the events that make up the recurring event `ical_uid` in
  `calendar_id`, unexpanded: its master, the occurrences edited on their
  own, and, with `status` `cancelled`, those cancelled on their own. Each
  occurrence names the master in `recurringEventId`.
  """
  @impl CalendarAPIBehaviour
  @spec list_series_events(CalendarIntegrationSchema.t(), String.t(), String.t()) ::
          {:ok, [calendar_event()]} | api_error()
  def list_series_events(%CalendarIntegrationSchema{} = integration, calendar_id, ical_uid) do
    params = %{"iCalUID" => ical_uid, "showDeleted" => "true"}

    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      with {:ok, %{events: events}} <- EventListing.fetch_all(token, calendar_id, params),
           do: {:ok, events}
    end)
  end

  @doc """
  Deletes an event from the specified calendar. One Google says is deleted
  already (410) is `:not_found`, like one it does not know (404).
  """
  @impl CalendarAPIBehaviour
  @spec delete_event(CalendarIntegrationSchema.t(), String.t(), String.t()) ::
          :ok | api_error()
  def delete_event(%CalendarIntegrationSchema{} = integration, calendar_id, event_id) do
    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      google_event_id = EventMapper.uuid_to_google_event_id(event_id)

      case make_request(:delete, event_path(calendar_id, google_event_id), token, %{
             "sendUpdates" => "none"
           }) do
        {:ok, _response} -> :ok
        {:error, :gone, message} -> {:error, :not_found, message}
        error -> error
      end
    end)
  end

  @doc """
  Moves the event `event_id` from `calendar_id` to `destination_calendar_id`
  of the same account (`events.move`). The event keeps its id and
  `iCalUID`, and a recurring event's master takes every instance with it,
  instances edited on their own and exceptions included, and its
  conference. Answers the event as it is on the destination.
  """
  @impl CalendarAPIBehaviour
  @spec move_event(CalendarIntegrationSchema.t(), String.t(), String.t(), String.t()) ::
          {:ok, calendar_event()} | api_error()
  def move_event(
        %CalendarIntegrationSchema{} = integration,
        calendar_id,
        event_id,
        destination_calendar_id
      ) do
    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      google_event_id = EventMapper.uuid_to_google_event_id(event_id)

      make_request(
        :post,
        event_path(calendar_id, google_event_id) <> "/move",
        token,
        %{"destination" => destination_calendar_id, "sendUpdates" => "none"}
      )
    end)
  end

  @doc """
  Fetches the incremental event list for the integration using the stored sync token.

  Returns `{:ok, %{events: [...], next_sync_token: token}}` on success,
  `{:error, :gone, message}` when the sync token has expired (HTTP 410),
  or another error tuple on failure. Logging a failure is the caller's, here
  and in `bootstrap_sync/1`.
  """
  @impl CalendarAPIBehaviour
  @spec list_events_incremental(CalendarIntegrationSchema.t()) ::
          {:ok, %{events: [map()], next_sync_token: String.t() | nil}}
          | {:error, :gone, String.t()}
          | api_error()
  def list_events_incremental(%CalendarIntegrationSchema{google_sync_token: nil}) do
    {:error, :no_sync_token}
  end

  def list_events_incremental(%CalendarIntegrationSchema{} = integration) do
    calendar_id = Defaults.booking_calendar_id(integration)
    sync_token = integration.google_sync_token

    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      # `syncToken` and `pageToken` travel together through every page of a
      # delta listing. That is what Google's own incremental-sync sample does
      # and what this code has always done; it looks redundant and is not.
      # `singleEvents` repeats the bootstrap's, as a token requires: without
      # it a series changed since the bootstrap arrives as its unexpanded
      # master and is cached as one event in place of its occurrences.
      EventListing.fetch_all(
        token,
        calendar_id,
        %{"syncToken" => sync_token, "singleEvents" => "true"},
        quiet: true
      )
    end)
  end

  @doc """
  Performs an initial (full) sync for a fresh integration or after sync-token
  expiry. Paginates `GET /events` with no sync token, returning every event in
  the configured sync window together with the `nextSyncToken` that represents
  the state after the listing — the exact value callers should persist so that
  subsequent `list_events_incremental/1` calls return deltas only.

  This is the one path that always works on self-hosted deployments: it has no
  dependency on `:webhook_base_url` and no dependency on an existing sync token.
  """
  @impl CalendarAPIBehaviour
  @spec bootstrap_sync(CalendarIntegrationSchema.t()) ::
          {:ok, %{events: [map()], next_sync_token: String.t() | nil}} | api_error()
  def bootstrap_sync(%CalendarIntegrationSchema{} = integration) do
    calendar_id = Defaults.booking_calendar_id(integration)
    {start_time, end_time} = Sync.window()

    base = %{
      "timeMin" => DateTime.to_iso8601(start_time),
      "timeMax" => DateTime.to_iso8601(end_time),
      "singleEvents" => "true"
    }

    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      EventListing.fetch_all(token, calendar_id, base, quiet: true)
    end)
  end

  @doc """
  Refreshes the access token using the refresh token.
  """
  @impl CalendarAPIBehaviour
  @spec refresh_token(CalendarIntegrationSchema.t()) ::
          {:ok, {String.t(), String.t(), DateTime.t()}} | api_error()
  def refresh_token(%CalendarIntegrationSchema{} = integration) do
    integration = CalendarIntegrationSchema.decrypt_oauth_tokens(integration)

    ApiResponse.token_refresh(
      TokenEndpoint.refresh_grant(GoogleConfig, integration.refresh_token, nil,
        log_context: [
          integration_id: integration.id,
          user_id: integration.user_id,
          provider: :google
        ]
      )
    )
  end

  @doc """
  Validates if the current token is still valid (not expired).
  """
  @impl CalendarAPIBehaviour
  @spec token_valid?(CalendarIntegrationSchema.t()) :: boolean()
  def token_valid?(%CalendarIntegrationSchema{} = integration) do
    Refresh.valid?(integration.token_expires_at)
  end

  @doc """
  Registers a Google Calendar push notification channel for the integration.

  Delegates to `Tymeslot.Integrations.Calendar.Google.PushChannel`.
  """
  @impl CalendarAPIBehaviour
  @spec register_push_channel(CalendarIntegrationSchema.t()) ::
          {:ok, CalendarIntegrationSchema.t()}
          | {:error, :webhook_base_url_not_configured}
          | {:error, :circuit_open}
          | api_error()
  def register_push_channel(%CalendarIntegrationSchema{} = integration) do
    PushChannel.register_push_channel(integration)
  end

  # --- HTTP plumbing (used by sibling modules) ---

  @doc false
  @spec make_request(atom(), String.t(), String.t(), map()) ::
          {:ok, map()} | api_error()
  def make_request(method, path, token, params \\ %{}) do
    HTTP.request(method, @base_url, path, token,
      params: params,
      response_handler: &handle_http_response(&1, path)
    )
  end

  @doc false
  @spec make_request_with_body(atom(), String.t(), String.t(), map(), keyword()) ::
          {:ok, map()} | api_error()
  def make_request_with_body(method, path, token, body, opts \\ []) do
    HTTP.request_with_body(
      method,
      @base_url,
      path,
      token,
      body,
      Keyword.merge([response_handler: &handle_http_response(&1, path)], opts)
    )
  end

  # Calendar ids can carry reserved characters (a holiday calendar's has a
  # `#`), so each id is encoded as a single path segment.
  defp events_path(calendar_id), do: "/calendars/#{HTTP.segment(calendar_id)}/events"

  defp event_path(calendar_id, event_id),
    do: events_path(calendar_id) <> "/" <> HTTP.segment(event_id)

  # --- HTTP response handling ---

  defp handle_http_response(response, path) do
    ApiResponse.handle(response, path, label: "Google Calendar", custom: &ApiStatus.classify/1)
  end

  defp handle_create_response(response, path) do
    ApiResponse.handle(response, path,
      label: "Google Calendar",
      custom: &ApiStatus.classify_create/1
    )
  end

  # A colour to patch: the Google id of a palette key, `:clear` for none.
  defp colour_patch(nil), do: :clear
  defp colour_patch(colour), do: EventColour.google_color_id(colour)

  defp color_id(:clear), do: nil
  defp color_id(color_id), do: color_id
end
