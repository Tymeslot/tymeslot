defmodule Tymeslot.Integrations.Calendar.Outlook.CalendarAPI do
  @moduledoc """
  Microsoft Graph API client for Outlook Calendar using direct HTTP calls.
  Handles authentication, token refresh, and calendar CRUD operations.
  """

  @behaviour Tymeslot.Integrations.Calendar.Outlook.CalendarAPIBehaviour

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Integrations.Calendar.HTTP
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPIBehaviour
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarOwner
  alias Tymeslot.Integrations.Calendar.Outlook.CreatableEvent
  alias Tymeslot.Integrations.Calendar.Outlook.EventMapper
  alias Tymeslot.Integrations.Calendar.Outlook.GraphStatus
  alias Tymeslot.Integrations.Calendar.Outlook.GraphSubscription
  alias Tymeslot.Integrations.Calendar.Outlook.OccurrenceStubs
  alias Tymeslot.Integrations.Calendar.Outlook.Paging
  alias Tymeslot.Integrations.Calendar.Outlook.TymeslotFingerprint
  alias Tymeslot.Integrations.Calendar.Shared.ReadPageSize
  alias Tymeslot.Integrations.Calendar.Tokens
  alias Tymeslot.Integrations.Shared.ApiResponse
  alias Tymeslot.Integrations.Shared.MicrosoftConfig
  alias Tymeslot.Integrations.Shared.OAuth.Refresh
  alias Tymeslot.Integrations.Shared.OAuth.TokenEndpoint

  require Logger

  @base_url "https://graph.microsoft.com/v1.0"
  @list_page_size 1000

  # The answers by which a calendar says for good that it will not be searched.
  @refusals [:unauthorized, :forbidden, :refused, :not_found, :gone]
  @silent_event_headers [
    {"Content-Type", "application/json"},
    {"Prefer", "outlook.calendar-update.disableNotifications"}
  ]

  # Every field `EventNormaliser` reads, for both the calendar read and the
  # single-event read the change-notification sync caches from: a field left
  # out is cached as absent. `originalStartTimeZone` is the event's own zone:
  # with `Prefer: outlook.timezone="UTC"` every `start.timeZone` reads UTC.
  @event_select_fields "id,iCalUId,subject,body,location,start,end,showAs,sensitivity,isCancelled,responseStatus,isAllDay,organizer,attendees,isReminderOn,reminderMinutesBeforeStart,recurrence,seriesMasterId,type,originalStart,originalStartTimeZone,originalEndTimeZone"

  @type calendar_event :: %{
          id: String.t(),
          ical_uid: String.t() | nil,
          summary: String.t() | nil,
          description: String.t() | nil,
          location: String.t() | nil,
          start: map(),
          end: map(),
          status: String.t() | nil
        }

  @type api_error :: CalendarAPIBehaviour.api_error()

  @doc """
  Lists all accessible calendars for the authenticated user.
  """
  @impl CalendarAPIBehaviour
  @spec list_calendars(CalendarIntegrationSchema.t()) :: {:ok, [map()]} | api_error()
  def list_calendars(%CalendarIntegrationSchema{} = integration) do
    # Select only necessary fields to avoid API issues
    params = %{
      "$select" =>
        "id,name,canEdit,canShare,canViewPrivateItems,changeKey,color,hexColor,isDefaultCalendar,isRemovable,owner"
    }

    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      Paging.list_all(token, "/me/calendars", params)
    end)
  end

  @doc """
  Lists events for a specific calendar within a date range.
  """
  @impl CalendarAPIBehaviour
  @spec list_events(CalendarIntegrationSchema.t(), String.t(), DateTime.t(), DateTime.t()) ::
          {:ok, [calendar_event()]} | api_error()
  def list_events(%CalendarIntegrationSchema{} = integration, calendar_id, start_time, end_time) do
    params = build_events_query_params(start_time, end_time)
    path = calendar_scope(calendar_id, "/calendarView")
    list_events_for_path(integration, path, params)
  end

  @doc """
  Lists events for the primary calendar within a date range.
  """
  @impl CalendarAPIBehaviour
  @spec list_primary_events(CalendarIntegrationSchema.t(), DateTime.t(), DateTime.t()) ::
          {:ok, [calendar_event()]} | api_error()
  def list_primary_events(%CalendarIntegrationSchema{} = integration, start_time, end_time) do
    params = build_events_query_params(start_time, end_time)
    path = "/me/calendarView"
    list_events_for_path(integration, path, params)
  end

  @doc """
  Creates a new event in the primary calendar.
  """
  @impl CalendarAPIBehaviour
  @spec create_event(CalendarIntegrationSchema.t(), map()) ::
          {:ok, calendar_event()} | api_error() | CalendarAPIBehaviour.write_refusal()
  def create_event(%CalendarIntegrationSchema{} = integration, event_data) do
    with {:ok, body} <- create_body(integration, nil, event_data) do
      Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
        with {:ok, response} <-
               make_request_with_body(:post, "/me/events", token, body,
                 headers: @silent_event_headers
               ) do
          {:ok, List.first(convert_to_common_format([response]))}
        end
      end)
    end
  end

  @doc """
  Creates a new event in a specific calendar.
  """
  @impl CalendarAPIBehaviour
  @spec create_event(CalendarIntegrationSchema.t(), String.t(), map()) ::
          {:ok, calendar_event()} | api_error() | CalendarAPIBehaviour.write_refusal()
  def create_event(%CalendarIntegrationSchema{} = integration, calendar_id, event_data) do
    with {:ok, body} <- create_body(integration, calendar_id, event_data) do
      Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
        with {:ok, response} <-
               make_request_with_body(:post, calendar_scope(calendar_id, "/events"), token, body,
                 headers: @silent_event_headers
               ) do
          {:ok, List.first(convert_to_common_format([response]))}
        end
      end)
    end
  end

  @doc """
  Updates an existing event in the primary calendar.
  """
  @impl CalendarAPIBehaviour
  @spec update_event(CalendarIntegrationSchema.t(), String.t(), map()) ::
          {:ok, calendar_event()} | api_error() | CalendarAPIBehaviour.write_refusal()
  def update_event(%CalendarIntegrationSchema{} = integration, event_id, event_data) do
    with {:ok, body} <- event_body(event_data) do
      Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
        with {:ok, response} <-
               make_request_with_body(:patch, event_path(event_id), token, body,
                 headers: @silent_event_headers
               ) do
          {:ok, List.first(convert_to_common_format([response]))}
        end
      end)
    end
  end

  @doc """
  Updates an existing event in a specific calendar, or wherever it is when
  `calendar_id` is nil or `"primary"`.
  """
  @impl CalendarAPIBehaviour
  @spec update_event(CalendarIntegrationSchema.t(), String.t(), String.t(), map()) ::
          {:ok, calendar_event()} | api_error() | CalendarAPIBehaviour.write_refusal()
  def update_event(%CalendarIntegrationSchema{} = integration, calendar_id, event_id, event_data) do
    with {:ok, body} <- event_body(event_data) do
      Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
        with {:ok, response} <-
               make_request_with_body(:patch, event_in(calendar_id, event_id), token, body,
                 headers: @silent_event_headers
               ) do
          {:ok, List.first(convert_to_common_format([response]))}
        end
      end)
    end
  end

  @doc """
  Patches the event `event_id` with `body` exactly as given: a Graph event
  body carrying only the keys to change, which Graph merges into the event.
  Unlike `update_event/3,4`, nothing is added to the body, so a key it
  leaves out keeps its value on the event.

  The event is addressed through the calendar `calendar_id` (see
  `Outlook.EventAddress`), or, when it is nil, wherever the account's own
  mailbox holds it. The same holds for every call here that takes an event
  by id with a calendar.
  """
  @impl CalendarAPIBehaviour
  @spec patch_event(CalendarIntegrationSchema.t(), String.t() | nil, String.t(), map()) ::
          {:ok, calendar_event()} | api_error()
  def patch_event(%CalendarIntegrationSchema{} = integration, calendar_id, event_id, body) do
    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      with {:ok, response} <-
             make_request_with_body(:patch, event_in(calendar_id, event_id), token, body,
               headers: @silent_event_headers
             ) do
        {:ok, List.first(convert_to_common_format([response]))}
      end
    end)
  end

  @doc """
  Creates `body`, a Graph event body written as it is, in the calendar
  `calendar_id`. Unlike `create_event/2,3`, nothing is mapped or added, and
  the event is answered as Graph returned it, with its `id` and `iCalUId`.
  """
  @impl CalendarAPIBehaviour
  @spec insert_event(CalendarIntegrationSchema.t(), String.t(), map()) ::
          {:ok, map()} | api_error()
  def insert_event(%CalendarIntegrationSchema{} = integration, calendar_id, body)
      when is_binary(calendar_id) do
    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      make_request_with_body(:post, calendar_scope(calendar_id, "/events"), token, body,
        headers: @silent_event_headers
      )
    end)
  end

  @doc """
  The id of the calendar that holds the event `event_id`, by which the
  account reaches it.

  Addressed through the calendar `calendar_id`, the answer is that calendar
  once Graph confirms the event is there: the account reaches another
  person's calendar only by the id its own mailbox lists it under, which
  need not be the one the calendar's owner knows it by. Without a calendar,
  it is the calendar of the account's own mailbox that Graph states holds
  the event, and an answer without one is `{:error, :unknown_calendar}`.
  """
  @impl CalendarAPIBehaviour
  @spec get_event_calendar_id(CalendarIntegrationSchema.t(), String.t() | nil, String.t()) ::
          {:ok, String.t()} | {:error, :unknown_calendar} | api_error()
  def get_event_calendar_id(%CalendarIntegrationSchema{} = integration, nil, event_id) do
    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      case make_request(:get, event_path(event_id, "/calendar"), token, %{"$select" => "id"}) do
        {:ok, %{"id" => id}} when is_binary(id) and id != "" -> {:ok, id}
        {:ok, _no_id} -> {:error, :unknown_calendar}
        error -> error
      end
    end)
  end

  def get_event_calendar_id(%CalendarIntegrationSchema{} = integration, calendar_id, event_id) do
    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      case make_request(:get, event_in(calendar_id, event_id), token, %{"$select" => "id"}) do
        {:ok, _event} -> {:ok, calendar_id}
        error -> error
      end
    end)
  end

  @doc """
  Fetches one event by its Graph event id. A deleted event answers 404; a
  cancelled meeting can still come back with `"isCancelled" => true`.

  `calendar_id:` names the calendar that holds it, which is the only way to
  reach an event in a calendar another person shares with the account.
  Without one, or with `"primary"`, the event is looked up in the account's
  own mailbox, whichever of its calendars holds it.

  Its `body` comes as plain text, unless `body: :stored` asks for it in the
  format it is stored in (HTML, as Outlook writes it), for a copy of the
  event that keeps it as it is.
  """
  @impl CalendarAPIBehaviour
  @spec get_event(CalendarIntegrationSchema.t(), String.t(), keyword()) ::
          {:ok, map()} | api_error()
  def get_event(%CalendarIntegrationSchema{} = integration, event_id, opts \\ []) do
    {calendar_id, opts} = Keyword.pop(opts, :calendar_id)

    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      make_request(:get, event_in(calendar_id, event_id), token, %{}, opts)
    end)
  end

  @doc """
  The series master `master_id`, addressed through the calendar
  `calendar_id` (see `patch_event/4`), with what its repeat rule is read from
  (its type, `recurrence` and first start), its `iCalUId`, which no
  occurrence carries, and what its occurrences take from it when Graph lists
  them as stubs (`Outlook.OccurrenceStubs`). Through the circuit breaker,
  which counts only failures that say Graph is unwell, so a master that is
  gone (404) does not trip it; an open breaker answers `{:error,
  :circuit_open}`. A failure is left for the caller to log: a series deleted
  while its occurrences are still cached is an expected answer.
  """
  @impl CalendarAPIBehaviour
  @spec get_series_master(CalendarIntegrationSchema.t(), String.t() | nil, String.t()) ::
          {:ok, map()} | api_error() | {:error, term()}
  def get_series_master(%CalendarIntegrationSchema{} = integration, calendar_id, master_id) do
    params = %{
      "$select" =>
        Enum.join(~w(id type recurrence start iCalUId) ++ OccurrenceStubs.master_fields(), ",")
    }

    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      CalendarCircuitBreaker.with_breaker(:outlook, [quiet: true], fn ->
        make_request(:get, event_in(calendar_id, master_id), token, params)
      end)
    end)
  end

  @doc """
  The occurrences of the series master `master_id`, addressed through the
  calendar `calendar_id` (see `patch_event/4`), changed on their own:
  `exceptionOccurrences`, the edited ones as events, and
  `cancelledOccurrences`, the occurrence ids of the cancelled ones. Graph
  answers an expanded exception with the `$select`ed fields only, so it
  selects every field a copy takes (`Outlook.CreatableEvent`) and the
  timing, and each `body` comes in the format it is stored in.
  """
  @impl CalendarAPIBehaviour
  @spec get_series_exceptions(CalendarIntegrationSchema.t(), String.t() | nil, String.t()) ::
          {:ok, map()} | api_error()
  def get_series_exceptions(%CalendarIntegrationSchema{} = integration, calendar_id, master_id) do
    params = %{
      "$select" =>
        Enum.join(
          ~w(id cancelledOccurrences exceptionOccurrences originalStart start end attendees) ++
            CreatableEvent.copied_fields(),
          ","
        ),
      "$expand" => "exceptionOccurrences"
    }

    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      make_request(:get, event_in(calendar_id, master_id), token, params, body: :stored)
    end)
  end

  @doc """
  The occurrences of the series master `event_id`, addressed through the
  calendar `calendar_id` (see `patch_event/4`), between `start_time` and
  `end_time`, as Graph expands them (cancelled ones left out).
  """
  @impl CalendarAPIBehaviour
  @spec list_instances(
          CalendarIntegrationSchema.t(),
          String.t() | nil,
          String.t(),
          DateTime.t(),
          DateTime.t()
        ) :: {:ok, [calendar_event()]} | api_error()
  def list_instances(
        %CalendarIntegrationSchema{} = integration,
        calendar_id,
        event_id,
        start_time,
        end_time
      ) do
    params = build_events_query_params(start_time, end_time)
    list_events_for_path(integration, event_in(calendar_id, event_id, "/instances"), params)
  end

  @doc """
  Finds the signed-in user's events carrying the iCalendar UID `ical_uid`, in
  every calendar of the mailbox it can write to. An event keeps its iCalendar
  UID when it moves to another calendar, where its Graph id changes, so this
  finds an event that `get_event/2` no longer does. A calendar the account
  can only read is not asked: nothing can have been moved into it.

  The list includes calendars other people share with the account, and one
  of those refusing the read does not hide an event found elsewhere: it is
  logged, and answered only when no calendar holds the event, since the
  event may then be in the one that refused. A refusal from one of the
  account's own calendars is answered at once. `{:ok, []}` therefore means
  every calendar asked answered and none holds it. Each event found carries
  the id of the calendar it was found in as `"calendarId"`, which Graph's
  event does not, so that it can be read there (`get_event/3`).

  With `shared_refusals: :name` that answer is
  `{:error, :shared_calendar_refused, message}`, for a caller that lets a
  shared calendar's refusal pass but not one of the account's own. A calendar
  that fails to answer for the moment fails the search under its own name.
  """
  @impl CalendarAPIBehaviour
  @spec find_events_by_ical_uid(CalendarIntegrationSchema.t(), String.t(), keyword()) ::
          {:ok, [map()]} | api_error()
  def find_events_by_ical_uid(%CalendarIntegrationSchema{} = integration, ical_uid, opts \\ []) do
    params = %{
      "$filter" => "iCalUId eq '#{String.replace(ical_uid, "'", "''")}'",
      "$select" => "id,iCalUId,isCancelled,isOrganizer,attendees"
    }

    search_calendars(integration, params, %{
      own: [],
      shared: [],
      name_shared?: opts[:shared_refusals] == :name
    })
  end

  @doc """
  Finds the events written by the create named `creation_key`, by the mark it
  put on them (`TymeslotFingerprint.creation_mark/1`). Only events that carry
  the mark are answered, whatever Graph made of the filter.

  Graph documents the filter for the events of the mailbox (`/me/events`), so
  these are asked first, and an event found there names no `"calendarId"`. Not
  for those of one calendar, so where nothing is found each calendar
  `find_events_by_ical_uid/3` searches is asked too, and one that refuses the
  filter is logged and taken to hold no such event.
  """
  @impl CalendarAPIBehaviour
  @spec find_created_events(CalendarIntegrationSchema.t(), String.t()) ::
          {:ok, [map()]} | api_error()
  def find_created_events(%CalendarIntegrationSchema{} = integration, creation_key) do
    property = "id eq '#{TymeslotFingerprint.creation_property_id()}'"
    mark = TymeslotFingerprint.creation_mark(creation_key)

    params = %{
      "$filter" =>
        "singleValueExtendedProperties/Any(ep: ep/#{property} and ep/value eq '#{mark}')",
      "$select" => "id,isOrganizer,attendees",
      "$expand" => "singleValueExtendedProperties($filter=#{property})"
    }

    with {:ok, []} <- integration |> search_mailbox(params) |> marked(creation_key) do
      integration
      |> search_calendars(params, %{own: [:refused], shared: @refusals})
      |> marked(creation_key)
    end
  end

  defp marked({:ok, events}, creation_key),
    do: {:ok, Enum.filter(events, &TymeslotFingerprint.created_by?(&1, creation_key))}

  defp marked(failure, _creation_key), do: failure

  defp search_mailbox(integration, params) do
    with {:error, :refused, _message} = error <-
           list_events_for_path(integration, "/me/events", params) do
      log_refused_lookup(integration, error)
      {:ok, []}
    end
  end

  # `ignored`: the errors by which an own and a shared calendar are taken to
  # hold nothing, and whether the refusal of a shared one is to be named.
  defp search_calendars(integration, params, ignored) do
    with {:ok, calendars} <- list_calendars(integration) do
      calendars
      |> CalendarOwner.owners(integration.provider_account_email)
      |> Enum.reject(fn {calendar, _owner} -> calendar["canEdit"] == false end)
      |> Enum.reduce_while({[], nil}, &search_calendar({integration, params, ignored}, &1, &2))
      |> name_refusal(ignored)
      |> lookup_result()
    end
  end

  defp search_calendar(search, {%{"id" => calendar_id}, owner}, {found, refused}) do
    {integration, params, ignored} = search
    ignored = if owner, do: ignored.shared, else: ignored.own

    case list_events_for_path(integration, calendar_path(calendar_id, "/events"), params) do
      {:ok, events} ->
        {:cont, {found ++ in_calendar(events, calendar_id), refused}}

      error ->
        ignored? = error_type(error) in ignored
        if owner || ignored?, do: log_refused_lookup(integration, error)

        cond do
          ignored? -> {:cont, {found, refused}}
          is_nil(owner) -> {:halt, {:own_error, error}}
          # Each is logged. The one answered is the first, or the first that
          # is no refusal, since the search can then be made again.
          true -> {:cont, {found, unanswered(refused, error)}}
        end
    end
  end

  defp unanswered(nil, error), do: error

  defp unanswered(earlier, error),
    do: if(refusal?(earlier) and not refusal?(error), do: error, else: earlier)

  defp refusal?(error), do: error_type(error) in @refusals

  defp name_refusal({[], error}, %{name_shared?: true}) when error != nil do
    if refusal?(error),
      do: {[], {:error, :shared_calendar_refused, "A shared calendar refused the search"}},
      else: {[], error}
  end

  defp name_refusal(result, _ignored), do: result

  defp error_type({:error, type, _message}), do: type
  defp error_type({:error, type}), do: type

  defp lookup_result({:own_error, error}), do: error
  defp lookup_result({[], nil}), do: {:ok, []}
  defp lookup_result({[], refused}), do: refused
  defp lookup_result({found, _refused}), do: {:ok, found}

  defp in_calendar(events, calendar_id),
    do: Enum.map(events, &Map.put(&1, "calendarId", calendar_id))

  defp log_refused_lookup(integration, error) do
    Logger.warning("An Outlook calendar did not answer an event lookup",
      calendar_integration_id: integration.id,
      reason: LogFormat.reason(error)
    )
  end

  @doc """
  Deletes an event from a specific calendar, or wherever it is when
  `calendar_id` is nil or `"primary"`.

  An event that is not there answers `:not_found`, which does not say that it
  is gone: Graph answers the old id of an event moved to another calendar the
  same way (`Outlook.EventDeletion`).
  """
  @impl CalendarAPIBehaviour
  @spec delete_event(CalendarIntegrationSchema.t(), String.t() | nil, String.t()) ::
          :ok | api_error()
  def delete_event(%CalendarIntegrationSchema{} = integration, calendar_id, event_id) do
    path = event_in(calendar_id, event_id)

    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      with {:ok, _response} <- make_request(:delete, path, token, %{}), do: :ok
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
      TokenEndpoint.refresh_grant(
        MicrosoftConfig,
        integration.refresh_token,
        integration.oauth_scope || MicrosoftConfig.scope(),
        log_context: [
          integration_id: integration.id,
          user_id: integration.user_id,
          provider: :outlook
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
  Registers a Microsoft Graph change notification subscription for the integration,
  fetches an initial delta snapshot, and persists all subscription state to the database.

  Delegates to `Tymeslot.Integrations.Calendar.Outlook.GraphSubscription.register/1`.
  """
  @impl CalendarAPIBehaviour
  @spec register_graph_subscription(CalendarIntegrationSchema.t()) ::
          {:ok, CalendarIntegrationSchema.t()}
          | {:error, :webhook_base_url_not_configured}
          | {:error, term()}
          | api_error()
  def register_graph_subscription(%CalendarIntegrationSchema{} = integration) do
    GraphSubscription.register(integration)
  end

  @doc """
  Performs the initial delta fetch for the integration, populating the cache
  and seeding `graph_delta_link`. Works without a webhook URL — this is the
  bootstrap path that lets self-hosted deployments sync correctly.

  Delegates to `Tymeslot.Integrations.Calendar.Outlook.GraphSubscription.bootstrap_sync/2`.
  """
  @impl CalendarAPIBehaviour
  @spec bootstrap_sync(CalendarIntegrationSchema.t()) ::
          {:ok, CalendarIntegrationSchema.t()}
          | {:error, term()}
          | api_error()
  def bootstrap_sync(%CalendarIntegrationSchema{} = integration) do
    GraphSubscription.bootstrap_sync(integration)
  end

  @doc """
  Fetches a single raw Graph event by its provider event ID.

  Returns the raw decoded JSON map (not converted to common format), with
  the Tymeslot extended property expanded. Takes a bare token because the
  caller (`Tymeslot.Workers.SyncOutlookCalendarWorker`) manages token
  refresh and circuit-breaking around it.
  """
  @spec get_event_raw(String.t(), String.t()) :: {:ok, map()} | api_error()
  def get_event_raw(token, event_id) do
    make_request(:get, event_path(event_id), token, event_fields())
  end

  # HTTP plumbing — used internally and by GraphSubscription

  # Reads ask for UTC, and for bodies as plain text unless `body: :stored`.
  @doc false
  @spec make_request(atom(), String.t(), String.t(), map(), keyword()) ::
          {:ok, map()} | api_error()
  def make_request(method, path, token, params, opts \\ []) do
    headers = [
      {"Content-Type", "application/json"},
      {"Prefer", read_preference(Keyword.get(opts, :body, :text))}
    ]

    HTTP.request(method, @base_url, path, token,
      params: params,
      headers: headers,
      http_options: Keyword.get(opts, :http_options, []),
      response_handler: &handle_response(&1, path)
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
      Keyword.merge([response_handler: &handle_response(&1, path)], opts)
    )
  end

  # Graph ids are base64 and may carry `/`, `+` or `=`, so each is encoded as
  # a single path segment.
  defp calendar_path(calendar_id, rest), do: "/me/calendars/#{HTTP.segment(calendar_id)}#{rest}"
  defp event_path(event_id, rest \\ ""), do: "/me/events/#{HTTP.segment(event_id)}#{rest}"

  # `"primary"` is not a Graph id. It names the account's default calendar
  # where no real id is known (`Defaults.booking_calendar_id/1`, rows cached
  # before calendar discovery), and Graph serves that calendar under `/me`.
  defp calendar_scope(calendar_id, rest) when calendar_id in [nil, "primary"], do: "/me#{rest}"
  defp calendar_scope(calendar_id, rest), do: calendar_path(calendar_id, rest)

  defp event_in(calendar_id, event_id, rest \\ ""),
    do: calendar_scope(calendar_id, "/events/#{HTTP.segment(event_id)}#{rest}")

  defp read_preference(:text), do: ~s(outlook.timezone="UTC", outlook.body-content-type="text")
  defp read_preference(:stored), do: ~s(outlook.timezone="UTC")

  # Response handling and error classification

  defp handle_response(response, path) do
    ApiResponse.handle(response, path, label: "Outlook Calendar", custom: &GraphStatus.classify/1)
  end

  # Query helpers

  defp build_events_query_params(start_time, end_time) do
    Map.merge(event_fields(), %{
      "startDateTime" => DateTime.to_iso8601(start_time),
      "endDateTime" => DateTime.to_iso8601(end_time),
      "$orderby" => "start/dateTime",
      "$top" => Integer.to_string(ReadPageSize.get(@list_page_size))
    })
  end

  defp event_fields do
    %{
      "$select" => @event_select_fields,
      "$expand" =>
        "singleValueExtendedProperties($filter=id eq '#{TymeslotFingerprint.property_id()}')"
    }
  end

  defp list_events_for_path(%CalendarIntegrationSchema{} = integration, path, params) do
    Tokens.with_access_token(integration, &__MODULE__.refresh_token/1, fn token ->
      Paging.list_all(token, path, params)
    end)
  end

  @doc """
  Converts raw Graph API event maps (string keys) to the internal common
  format (atom keys) used by `convert_event/1` in the Provider.
  """
  @spec convert_to_common_format([map()]) :: [map()]
  def convert_to_common_format(outlook_events) do
    Enum.map(outlook_events, fn event ->
      %{
        id: event["id"],
        ical_uid: event["iCalUId"],
        summary: event["subject"],
        description: get_in(event, ["body", "content"]),
        location: get_in(event, ["location", "displayName"]),
        start: event["start"],
        end: event["end"],
        is_all_day: event["isAllDay"] || false,
        status: if(event["isCancelled"], do: "cancelled", else: "confirmed"),
        show_as: event["showAs"],
        response_status: get_in(event, ["responseStatus", "response"])
      }
    end)
  end

  # The Graph body of an event Tymeslot writes, refused before any request
  # when its repeat rule has no Graph pattern.
  defp event_body(event_data) do
    with {:ok, body} <- EventMapper.format_event_data(event_data),
         do: {:ok, EventMapper.put_provenance(body, event_data)}
  end

  # A create's body also carries its `transactionId`, so a retried POST of the
  # same create answers with the event Graph already wrote, and a mark to find
  # that event by when no retry comes.
  defp create_body(integration, calendar_id, event_data) do
    with {:ok, body} <- event_body(event_data) do
      {:ok,
       body
       |> EventMapper.put_creation_mark(event_data)
       |> EventMapper.put_transaction_id({integration.id, calendar_id}, event_data)}
    end
  end
end
