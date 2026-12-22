defmodule Tymeslot.Integrations.Video.Providers.GoogleMeetProvider do
  @moduledoc """
  Google Meet video conferencing provider implementation.

  This provider creates Google Meet links via the **Google Meet REST API**
  (`meet.googleapis.com/v2/spaces`), which provisions a standalone meeting
  space. Crucially, a space is *not* a calendar event — so connecting Google
  Meet writes no second event into the user's Google Calendar alongside the
  booking event held on their own calendar provider
  (Radicale/Outlook/Google), and leaves no duplicate or orphaned event
  behind.

  Requires the `https://www.googleapis.com/auth/meetings.space.created` OAuth
  scope **and** the *Google Meet API* enabled on the Google Cloud project — the
  scope alone is not sufficient (the API returns `403 SERVICE_DISABLED` until
  the API is enabled in the Cloud console). A grant without the scope is
  refused at connection (`Tymeslot.Integrations.Video.OAuthCallback`), and one
  stored before that check is flagged for reconnecting at its first refusal.
  """

  @behaviour Tymeslot.Integrations.Video.Providers.ProviderBehaviour

  use Gettext, backend: TymeslotWeb.Gettext

  require Logger

  alias Tymeslot.AppEnv
  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.HTTPClient
  alias Tymeslot.Infrastructure.Logging.Redactor
  alias Tymeslot.Integrations.Calendar.Google.ApiStatus
  alias Tymeslot.Integrations.Shared.ApiResponse
  alias Tymeslot.Integrations.Shared.HttpAuth
  alias Tymeslot.Integrations.Shared.OAuth.GoogleOAuthHelper
  alias Tymeslot.Integrations.Shared.OAuth.Refresh
  alias Tymeslot.Integrations.Shared.ProviderConfigHelper
  alias Tymeslot.Integrations.Video.NeedsReauth
  alias Tymeslot.Integrations.Video.Providers.OAuthCredentials
  alias Tymeslot.Integrations.Video.Providers.OAuthRoom
  alias Tymeslot.Integrations.Video.RoomData

  # Room creation's requests to the provider's API. `request_timeout` caps each
  # whole response, so the budget below is a real bound; a create answers with
  # one small JSON body, so the cap waits no less than the receive timeout
  # alone did in practice. The API never redirects these requests, and one
  # that did would get a fresh budget, so redirects are refused.
  @create_request_options [receive_timeout: 45_000, request_timeout: 45_000, redirect: false]

  # A per-actor bucket shared across every OAuth-backed provider: the test
  # itself rides on a token that is already scarce, but without a charge
  # here it is unbounded and can burn the instance-wide OAuth quota shared
  # by every user.
  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def connection_test_bucket, do: :oauth

  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def config_schema do
    %{
      access_token: %{type: :string, required: true, description: "Google OAuth access token"},
      refresh_token: %{type: :string, required: true, description: "Google OAuth refresh token"},
      token_expires_at: %{type: :datetime, required: true, description: "Token expiration time"}
    }
  end

  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def validate_config(config) do
    ProviderConfigHelper.validate_required_fields(config, [
      :access_token,
      :refresh_token,
      :token_expires_at
    ])
  end

  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def create_meeting_room(config) do
    Logger.info("Creating Google Meet space")
    OAuthRoom.create_meeting_room(__MODULE__, config, "Google Meet")
  end

  @doc false
  # Pre-flight phase for `ProviderAdapter`'s circuit-breaker split (see the
  # comment on `ProviderAdapter.with_breaker/2`). Runs before the shared
  # Google Meet breaker is ever asked for permission.
  #
  # `ensure_valid_token/1` is network I/O, but against Google's OAuth host
  # rather than the Meet API, and its failures are classified before they
  # reach the breaker: a rejected/expired grant is the tenant's problem
  # (`{:error, _}`, bypasses the breaker entirely), while anything else — a
  # timeout or 5xx from the OAuth host — comes back as `{:provider_error, _}`
  # so the caller can still let the breaker witness it.
  @spec precheck_create_meeting_room(map()) ::
          {:ok, map()} | {:error, term()} | {:provider_error, term()}
  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def precheck_create_meeting_room(config) do
    OAuthRoom.classify_token_result(ensure_valid_token(config))
  end

  @doc false
  # The actual outbound Meet API call, meant to run behind the shared
  # breaker. Takes the refreshed config `precheck_create_meeting_room/1`
  # already resolved, so it never repeats the OAuth round-trip. The original
  # `config` argument is unused: Meet space creation needs no tenant data
  # beyond the access token already embedded in `valid_token`.
  @spec finish_create_meeting_room(map(), map()) :: {:ok, RoomData.t()} | {:error, term()}
  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def finish_create_meeting_room(valid_token, _config) do
    with {:ok, space} <- create_meet_space(valid_token),
         {:ok, room_data} <- extract_space_data(space) do
      Logger.info("Successfully created Google Meet space",
        room_ref: Redactor.fingerprint(room_data.room_id)
      )

      {:ok, room_data}
    else
      {:error, reason} = error ->
        log_create_meeting_room_error(reason)
        error
    end
  end

  defp log_create_meeting_room_error(reason) do
    Logger.error("Failed to create Google Meet space", reason: Redactor.redact(reason))
  end

  # The slowest creation refreshes the token (through the shared OAuth client,
  # at the HTTP client's default timeouts) and creates the space.
  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def room_creation_budget_ms,
    do:
      HTTPClient.request_budget_ms(:post) +
        HTTPClient.request_budget_ms(:post, @create_request_options)

  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def delete_meeting_room(space_id, config) when is_binary(space_id) and space_id != "" do
    Logger.info("Ending active Google Meet conference on cancellation",
      room_ref: Redactor.fingerprint(space_id)
    )

    case ensure_valid_token(config) do
      {:ok, valid_token} -> end_active_conference(valid_token, space_id)
      {:error, _reason} = error -> error
    end
  end

  def delete_meeting_room(_space_id, _config), do: :ok

  # Every participant gets the plain meeting URL. Google Meet has no per-person
  # join link: `uname` and `role` are not Meet parameters, and `authuser` only
  # selects a signed-in Google account, so a participant not signed in under
  # exactly that address is sent to a sign-in or account chooser instead of the
  # room. It would also put their email address into a forwardable link.
  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def create_join_url(%{meeting_url: meeting_url}, _name, _email, _role, _meeting_time)
      when is_binary(meeting_url) and meeting_url != "",
      do: {:ok, meeting_url}

  def create_join_url(_room_data, _name, _email, _role, _meeting_time),
    do: {:error, "Missing meeting URL in room data"}

  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def extract_room_id(meeting_url) when is_binary(meeting_url) and meeting_url != "" do
    uri = URI.parse(meeting_url)

    if uri.host == "meet.google.com" and uri.path do
      case String.split(uri.path, "/") do
        [_first, meeting_code] when meeting_code != "" -> meeting_code
        _other -> nil
      end
    else
      nil
    end
  rescue
    error ->
      Logger.warning("Failed to extract Google Meet room id from meeting URL",
        error: Exception.message(error)
      )

      nil
  end

  def extract_room_id(_url), do: nil

  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def perform_connection_test(config) do
    Logger.info("Testing Google Meet connection")

    with {:ok, valid_token} <- ensure_valid_token(config),
         {:ok, _calendar_list} <- get_calendar_list(valid_token) do
      {:ok, dgettext("integrations_video", "Google Meet connected successfully!")}
    else
      {:error, reason} ->
        Logger.error("Google Meet connection test failed", reason: Redactor.redact(reason))
        {:error, test_failure(reason, config)}
    end
  end

  # The scheduled health probe classifies a failure by its status
  # (`HealthCheck.ErrorAnalysis`); a test the owner asked for is read by them.
  defp test_failure({:http_error, _status, _message} = reason, %{
         connection_test_scope: :background
       }),
       do: reason

  defp test_failure({:http_error, status, _message}, _config) do
    test_failure_message(
      dgettext("integrations_video", "HTTP %{status} (see logs for details)", status: status)
    )
  end

  defp test_failure(reason, _config), do: test_failure_message(reason)

  defp test_failure_message(reason),
    do: dgettext("integrations_video", "Connection test failed: %{reason}", reason: reason)

  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  defdelegate build_config(integration, decrypted, opts), to: OAuthCredentials

  # Private helper functions (token validation, API calls)
  defp google_oauth_helper do
    AppEnv.get_env(:tymeslot, :google_calendar_oauth_helper, GoogleOAuthHelper)
  end

  @doc """
  Returns `config` carrying a valid access token, refreshing under a lock and
  persisting the result when the current one has expired.

  Public because it is the only correct way to obtain a Google token for a
  stored integration: `OAuthRoom.ensure_valid_token/3` stops two callers
  spending the same refresh token, writes the new credentials back, and honours
  the injectable `:google_calendar_oauth_helper`. Calling
  `GoogleOAuthHelper.refresh_access_token/2` directly does none of those.
  """
  @spec ensure_valid_token(map()) :: {:ok, map()} | {:error, any()}
  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def ensure_valid_token(config), do: OAuthRoom.ensure_valid_token(config, oauth_spec())

  # Google answers whether a token is still good from its stored expiry, and
  # keeps the scope the integration was granted on refresh. It does not rotate
  # its refresh token, so a failed write leaves the stored credentials usable.
  defp oauth_spec do
    %{
      helper: google_oauth_helper(),
      label: "Google Meet",
      validate_token: &validate_token/1,
      scope: &Map.get(&1, :oauth_scope),
      persist_failure: :best_effort
    }
  end

  defp validate_token(config) do
    if Refresh.valid?(Map.get(config, :token_expires_at)),
      do: {:ok, :valid},
      else: {:ok, :needs_refresh}
  end

  # Creates a standalone Google Meet space via the Meet REST API. An empty body
  # provisions a space with default settings; no calendar event is created.
  #
  # A 403 is either the Meet API being disabled for the Cloud project, which
  # Google says in `error.message` and the returned reason carries, or a grant
  # without the Meet scope (see `scope_rejection/2`).
  defp create_meet_space(config) do
    headers = [
      HttpAuth.bearer(Map.get(config, :access_token)),
      {"Content-Type", "application/json"}
    ]

    url = "https://meet.googleapis.com/v2/spaces"

    :post
    |> Config.http_client_module().request(url, "{}", headers, @create_request_options)
    |> ApiResponse.handle_tagged(api_options(custom: &scope_rejection(&1, config)))
    |> flag_on_unauthorized(config)
  end

  # Google's consent screen lets the account owner untick the Meet scope, and
  # a token granted without it is refused with a 403 whose `ErrorInfo` reason
  # is `ACCESS_TOKEN_SCOPE_INSUFFICIENT`. Refreshing keeps the grant as it is,
  # so only the owner reconnecting can fix it: flag the integration and return
  # a reason the room worker gives up on instead of retrying.
  defp scope_rejection({:ok, %{status: 403, body: body}}, config) do
    if scope_insufficient?(body) do
      flag_missing_scope(config)
      {:error, :insufficient_scope}
    else
      :default
    end
  end

  defp scope_rejection(_response, _config), do: :default

  defp scope_insufficient?(body) do
    with {:ok, decoded} <- decode_error_body(body),
         details when is_list(details) <- get_in(decoded, ["error", "details"]) do
      Enum.any?(details, &match?(%{"reason" => "ACCESS_TOKEN_SCOPE_INSUFFICIENT"}, &1))
    else
      _other -> false
    end
  end

  defp decode_error_body(body) when is_map(body), do: {:ok, body}
  defp decode_error_body(body) when is_binary(body), do: Jason.decode(body)
  defp decode_error_body(_body), do: :error

  defp flag_missing_scope(config) do
    NeedsReauth.flag(config,
      label: "Google Meet",
      event: "google_meet_missing_scope",
      cause: :missing_scope,
      message:
        dgettext_noop(
          "integrations_video",
          "Google Meet was connected without permission to create meetings. Please reconnect your Google account and allow Google Meet access."
        )
    )
  end

  # The access token was rejected even though it had survived token
  # validation/refresh — this indicates server-side revocation or consent
  # withdrawal at Google. Flag the integration so the dashboard shows the
  # "Reconnect required" badge immediately. Mirrors Zoom's flag_revoked_token/1.
  defp flag_on_unauthorized({:error, {:http_error, 401, _message}} = error, config) do
    flag_revoked_token(config)
    error
  end

  defp flag_on_unauthorized(result, _config), do: result

  # Ends the active conference on a space when a meeting is cancelled. The space
  # itself is not a calendar event and cannot be deleted via the API, but ending
  # any in-progress call is the closest equivalent to "tearing down the room".
  #
  # Best-effort by design: cancellation must never fail because of Meet cleanup.
  # The common case — no one is in the call — returns 400 FAILED_PRECONDITION,
  # which we treat as success. Legacy meetings stored a meeting *code* rather
  # than a space id, which yields 403/404 here; those are also treated as no-ops.
  defp end_active_conference(config, space_id) do
    headers = [
      HttpAuth.bearer(Map.get(config, :access_token)),
      {"Content-Type", "application/json"}
    ]

    url = "https://meet.googleapis.com/v2/spaces/#{space_id}:endActiveConference"

    :post
    |> Config.http_client_module().request(url, "{}", headers, [])
    |> ApiResponse.handle_tagged(
      api_options(custom: &no_conference_to_end(&1, space_id), log_level: :warning)
    )
  end

  defp no_conference_to_end({:ok, %{status: 200}}, _space_id), do: :ok

  # 400: no active conference. 403/404: space not addressable (e.g. a legacy
  # meeting-code id) or already gone. Nothing to tear down.
  defp no_conference_to_end({:ok, %{status: status}}, space_id) when status in [400, 403, 404] do
    Logger.debug("No active Google Meet conference to end; treating as success",
      room_ref: Redactor.fingerprint(space_id),
      status: status
    )

    :ok
  end

  defp no_conference_to_end(_response, _space_id), do: :default

  defp api_options(opts) do
    [label: "Google Meet", detail: &google_error_message/1] ++ opts
  end

  defp google_error_message(decoded), do: get_in(decoded, ["error", "message"])

  # Flags the integration as needing reauthentication after a 401 from Google —
  # i.e. the credentials are no longer accepted server-side. The dashboard
  # surfaces this via the "Reconnect required" badge on the video row. Purely
  # additive: it does not touch token validation or the refresh.
  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def flag_revoked_token(config) do
    NeedsReauth.flag(config,
      label: "Google Meet",
      event: "google_meet_token_revoked",
      cause: :expired_grant,
      message:
        dgettext_noop(
          "integrations_video",
          "Google Meet access was revoked. Please reconnect your Google account."
        )
    )
  end

  defp get_calendar_list(config) do
    headers = [
      HttpAuth.bearer(Map.get(config, :access_token)),
      {"Content-Type", "application/json"}
    ]

    url = "https://www.googleapis.com/calendar/v3/users/me/calendarList"

    response = Config.http_client_module().request(:get, url, "", headers, [])

    case ApiResponse.handle_tagged(response, label: "Google Calendar") do
      {:ok, list} ->
        {:ok, list}

      {:error, :malformed_response} ->
        {:error, dgettext("integrations_video", "Invalid JSON response from Google Calendar API")}

      {:error, {:http_error, 403, message}} ->
        {:error, {:http_error, forbidden_status(response), message}}

      {:error, {:http_error, _status, _message}} = error ->
        error

      {:error, reason} ->
        {:error, inspect(reason)}
    end
  end

  # Google also answers 403 when it throttles, which clears by itself; that
  # one is reported as the 429 it stands for.
  defp forbidden_status(response) do
    case ApiStatus.classify(response) do
      {:error, :rate_limited, _message} -> 429
      _refused -> 403
    end
  end

  # Extracts the room data we persist from a Meet space response. We store the
  # space *id* (the segment after `spaces/`) as the room_id, because that is the
  # identifier `endActiveConference` requires on cancellation — the meeting code
  # is not accepted there. The human-facing join link lives in `meeting_url`.
  defp extract_space_data(space) do
    meeting_url = space["meetingUri"]
    space_id = space_id_from_name(space["name"])

    cond do
      not (is_binary(meeting_url) and meeting_url != "") ->
        {:error, "Google Meet did not return a meeting URL"}

      is_nil(space_id) ->
        {:error, "Google Meet did not return a space identifier"}

      true ->
        {:ok, %RoomData{room_id: space_id, meeting_url: meeting_url, provider_data: space}}
    end
  end

  defp space_id_from_name("spaces/" <> id) when id != "", do: id
  defp space_id_from_name(_other), do: nil
end
