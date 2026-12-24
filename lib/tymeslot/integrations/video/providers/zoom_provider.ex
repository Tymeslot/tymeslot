defmodule Tymeslot.Integrations.Video.Providers.ZoomProvider do
  @moduledoc """
  Zoom video conferencing provider.

  Uses the Zoom REST API v2 with OAuth 2.0 user-managed authentication
  to create scheduled Zoom meetings on the connected user's account.
  Zoom is not a calendar provider — the join URL is embedded into
  calendar events created by the user's calendar provider.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.AppEnv
  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.HTTPClient
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Logging.Redactor
  alias Tymeslot.Integrations.Shared.ApiResponse
  alias Tymeslot.Integrations.Shared.HttpAuth
  alias Tymeslot.Integrations.Shared.ProviderConfigHelper
  alias Tymeslot.Integrations.Video.Providers.OAuthCredentials
  alias Tymeslot.Integrations.Video.Providers.OAuthRoom
  alias Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  alias Tymeslot.Integrations.Video.Providers.ZoomProvider.Payload
  alias Tymeslot.Integrations.Video.Providers.ZoomProvider.Reauth
  alias Tymeslot.Integrations.Video.Providers.ZoomProvider.Scopes
  alias Tymeslot.Integrations.Video.RoomData
  alias Tymeslot.Integrations.Video.Zoom.ZoomOAuthHelper

  require Logger

  @behaviour ProviderBehaviour

  @api_base_url "https://api.zoom.us/v2"

  # Room creation's requests to the provider's API. `request_timeout` caps each
  # whole response, so the budget below is a real bound; a create answers with
  # one small JSON body, so the cap waits no less than the receive timeout
  # alone did in practice. The API never redirects these requests, and one
  # that did would get a fresh budget, so redirects are refused.
  @create_request_options [receive_timeout: 45_000, request_timeout: 45_000, redirect: false]

  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def create_meeting_room(config) do
    Logger.info("Creating Zoom meeting room")
    OAuthRoom.create_meeting_room(__MODULE__, config, "Zoom")
  end

  @doc false
  # Pre-flight phase for `ProviderAdapter`'s circuit-breaker split (see the
  # comment on `ProviderAdapter.with_breaker/2`). Runs before the shared Zoom
  # breaker is ever asked for permission.
  #
  # Scope validation is pure, no network at all, so it can never represent
  # Zoom being down. Token acquisition *is* network I/O, but against Zoom's
  # OAuth host rather than its meetings API, and its failures are classified
  # before they reach the breaker: a refusal, such as an expired grant, says
  # nothing about Zoom being down (`{:error, _}`, bypasses the breaker
  # entirely), while an outage of the OAuth host, such as a timeout or 5xx,
  # comes back as `{:provider_error, _}` so the caller can still let the
  # breaker witness it.
  @spec precheck_create_meeting_room(map()) ::
          {:ok, String.t()} | {:error, term()} | {:provider_error, term()}
  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def precheck_create_meeting_room(config) do
    with {:ok, :valid} <- Reauth.validate_scope(config, :write) do
      OAuthRoom.classify_token_result(get_access_token(config))
    end
  end

  @doc false
  # The actual outbound Zoom API call, meant to run behind the shared
  # breaker. Takes the token `precheck_create_meeting_room/1` already
  # resolved, so it never repeats the OAuth round-trip.
  @spec finish_create_meeting_room(String.t(), map()) ::
          {:ok, RoomData.t()} | {:error, term()}
  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def finish_create_meeting_room(token, config) do
    with {:ok, {start_time, end_time}} <- Payload.get_meeting_times(config),
         {:ok, meeting, token} <- create_scheduled_meeting(token, start_time, end_time, config) do
      # Read the meeting back from Zoom to confirm it is retrievable before we
      # hand the join link to attendees. Exercises the meeting:read:meeting
      # scope and is best-effort: the meeting already exists, so a failed read
      # only warrants a log line, never a failed booking.
      verify_meeting_created(token, meeting["id"])

      room_data = %RoomData{
        room_id: to_string(meeting["id"]),
        meeting_url: meeting["join_url"],
        provider_data: %{
          passcode: meeting["password"],
          start_url: meeting["start_url"],
          host_email: meeting["host_email"]
        }
      }

      Logger.info("Successfully created Zoom meeting",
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
    Logger.error("Failed to create Zoom meeting", error: LogFormat.reason(reason))
  end

  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def flag_revoked_token(config), do: Reauth.flag_revoked_token(config)

  @doc """
  Returns `config` carrying a usable access token, refreshed and written back
  first if the stored one has expired (see
  `Tymeslot.Integrations.Video.AccessToken`).
  """
  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def ensure_valid_token(config), do: OAuthRoom.ensure_valid_token(config, oauth_spec())

  # The slowest creation refreshes the token (through the shared OAuth client,
  # at the HTTP client's default timeouts) and asks for the meeting, does both
  # once more when Zoom refuses the token, and reads the meeting back.
  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def room_creation_budget_ms,
    do:
      2 * HTTPClient.request_budget_ms(:post) +
        2 * HTTPClient.request_budget_ms(:post, @create_request_options) +
        HTTPClient.request_budget_ms(:get, @create_request_options)

  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def create_join_url(room_data, participant_name, _participant_email, _role, _meeting_time) do
    case room_data.meeting_url do
      nil ->
        {:error, "Missing meeting URL in room data"}

      # Nobody to name: the room's own link is the participant's link.
      base_url when participant_name in [nil, ""] ->
        {:ok, base_url}

      base_url ->
        encoded_name = URI.encode_www_form(participant_name)

        url =
          if String.contains?(base_url, "?") do
            "#{base_url}&uname=#{encoded_name}"
          else
            "#{base_url}?uname=#{encoded_name}"
          end

        {:ok, url}
    end
  end

  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def extract_room_id(meeting_url) when is_binary(meeting_url) do
    case Regex.run(~r/zoom\.us\/(?:j|my|w)\/(\d+)/, meeting_url) do
      [_full, id] -> id
      _no_match -> nil
    end
  end

  def extract_room_id(_other), do: nil

  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def perform_connection_test(config) do
    case get_access_token(config) do
      {:ok, _token} ->
        {:ok, dgettext("integrations_video", "Zoom connected successfully!")}

      {:error, reason} ->
        {:error,
         dgettext("integrations_video", "Failed to authenticate with Zoom: %{reason}",
           reason: inspect(reason)
         )}
    end
  end

  # A per-actor bucket shared across every OAuth-backed provider: the test
  # itself rides on a token that is already scarce, but without a charge
  # here it is unbounded and can burn the instance-wide OAuth quota shared
  # by every user.
  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def connection_test_bucket, do: :oauth

  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def config_schema do
    %{
      access_token: %{type: :string, required: true, description: "Zoom OAuth access token"},
      refresh_token: %{type: :string, required: true, description: "Zoom OAuth refresh token"},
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
  defdelegate build_config(integration, decrypted, opts), to: OAuthCredentials

  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def update_meeting_room(room_id, config) when is_binary(room_id) do
    Logger.info("Updating Zoom meeting room", room_ref: Redactor.fingerprint(room_id))

    with {:ok, :valid} <- Reauth.validate_scope(config, :update),
         {:ok, token} <- get_access_token(config),
         {:ok, {start_time, end_time}} <- Payload.get_meeting_times(config),
         :ok <- patch_scheduled_meeting(token, room_id, start_time, end_time, config) do
      Logger.info("Successfully updated Zoom meeting", room_ref: Redactor.fingerprint(room_id))
      :ok
    else
      {:error, reason} = error ->
        Logger.error("Failed to update Zoom meeting",
          room_ref: Redactor.fingerprint(room_id),
          error: LogFormat.reason(reason)
        )

        error
    end
  end

  @impl Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  def delete_meeting_room(room_id, config) when is_binary(room_id) do
    Logger.info("Deleting Zoom meeting room", room_ref: Redactor.fingerprint(room_id))

    with {:ok, :valid} <- Reauth.validate_scope(config, :delete),
         {:ok, token} <- get_access_token(config),
         :ok <- delete_scheduled_meeting(token, room_id, config) do
      Logger.info("Successfully deleted Zoom meeting", room_ref: Redactor.fingerprint(room_id))
      :ok
    else
      {:error, reason} = error ->
        Logger.error("Failed to delete Zoom meeting",
          room_ref: Redactor.fingerprint(room_id),
          error: LogFormat.reason(reason)
        )

        error
    end
  end

  # ----- Private -----

  defp get_access_token(config, opts \\ []) do
    with {:ok, valid} <- OAuthRoom.ensure_valid_token(config, oauth_spec(), opts) do
      {:ok, valid.access_token}
    end
  end

  # Zoom rotates its refresh token on every refresh, so a token it cannot
  # write back is one zoom.us has already invalidated: a failed write fails
  # the refresh.
  defp oauth_spec do
    helper = zoom_oauth_helper()

    %{
      helper: helper,
      label: "Zoom",
      validate_token: &helper.validate_token/1,
      scope: fn _config -> nil end,
      persist_failure: :fatal
    }
  end

  # Answers with the token Zoom accepted too, for the read-back.
  defp create_scheduled_meeting(token, start_time, end_time, config) do
    body = meeting_body(start_time, end_time, config)
    create = &api_request(:post, "/users/me/meetings", body, &1, @create_request_options)

    with {:answered, response, token} <- send_refreshing(create, token, config),
         {:ok, created} <- api_result(response, success: [201]),
         {:ok, meeting} <- Payload.meeting(created) do
      {:ok, meeting, token}
    end
  end

  defp meeting_body(start_time, end_time, config) do
    duration = max(div(DateTime.diff(end_time, start_time, :second), 60), 15)
    Jason.encode!(Payload.build_meeting_payload(start_time, duration, config))
  end

  # Sends a request with `token`. A 401 says Zoom refuses that token whatever
  # its stored expiry says, and that it did nothing, so the token is refreshed
  # once, past the expiry check, and the request sent again. The refused token
  # is the one this request carried, which may be newer than the config's if
  # the operation refreshed at its start.
  #
  # Answers with the response and the token that drew it. A refresh that fails
  # returns its own reason: only a refused grant, or a rotated token that could
  # not be saved, is for the owner to put right, which `ProviderAdapter`
  # decides for every operation alike.
  defp send_refreshing(request, token, config) do
    case request.(token) do
      {:ok, %Req.Response{status: 401}} ->
        with {:ok, fresh_token} <- get_access_token(config, refused_token: token),
             do: {:answered, request.(fresh_token), fresh_token}

      response ->
        {:answered, response, token}
    end
  end

  # A 401 reaches this only for a token refreshed a moment ago
  # (`send_refreshing/3`), so the grant itself is refused.
  defp api_result(response, opts) do
    case ApiResponse.handle_tagged(response, api_options(opts)) do
      {:error, {:http_error, 401, _message}} -> {:error, :unauthorized}
      result -> result
    end
  end

  defp api_request(verb, path, body, token, options) do
    Config.http_client_module().request(
      verb,
      @api_base_url <> path,
      body,
      request_headers(verb, token),
      options
    )
  end

  defp request_headers(verb, token) when verb in [:post, :patch],
    do: [HttpAuth.bearer(token), {"Content-Type", "application/json"}]

  defp request_headers(_verb, token), do: [HttpAuth.bearer(token)]

  # Best-effort read-back of a freshly created meeting via GET /meetings/{id}.
  # Confirms the meeting is retrievable and exercises the meeting:read:meeting
  # scope. Returns :ok regardless of outcome — the meeting already exists, so a
  # failed verification must not fail the booking.
  defp verify_meeting_created(_token, nil), do: :ok

  defp verify_meeting_created(token, meeting_id) do
    room_ref = Redactor.fingerprint(to_string(meeting_id))
    response = api_request(:get, "/meetings/#{meeting_id}", "", token, @create_request_options)

    case ApiResponse.handle_tagged(response, api_options(success: [200], log_level: :warning)) do
      {:ok, meeting} ->
        Logger.info("Verified Zoom meeting",
          room_ref: room_ref,
          meeting_status: Map.get(meeting, "status", "unknown")
        )

      {:error, reason} ->
        Logger.warning("Could not verify Zoom meeting after creation",
          room_ref: room_ref,
          error: LogFormat.reason(reason)
        )
    end
  end

  defp patch_scheduled_meeting(token, room_id, start_time, end_time, config),
    do: write_meeting(:patch, room_id, meeting_body(start_time, end_time, config), token, config)

  defp delete_scheduled_meeting(token, room_id, config),
    do: write_meeting(:delete, room_id, "", token, config)

  defp write_meeting(verb, room_id, body, token, config) do
    write = &api_request(verb, "/meetings/#{room_id}", body, &1, [])

    with {:answered, response, _token} <- send_refreshing(write, token, config),
         do: verb_result(verb, room_id, config, response)
  end

  # Every status a verb does not name below is an error, including the
  # 400/4711 that means the grant lacks the verb's scope.
  defp verb_result(verb, room_id, config, response) do
    custom = fn response ->
      with :default <- verb_status(verb, room_id, response),
           do: scope_rejection(response, config, verb)
    end

    api_result(response, success: [], custom: custom)
  end

  defp verb_status(:patch, _room_id, {:ok, %{status: 204}}), do: :ok

  defp verb_status(:patch, room_id, {:ok, %{status: 404}}) do
    Logger.warning("Zoom meeting no longer exists on reschedule",
      room_ref: Redactor.fingerprint(room_id)
    )

    {:error, :meeting_not_found}
  end

  defp verb_status(:delete, _room_id, {:ok, %{status: status}}) when status in [204, 200],
    do: :ok

  defp verb_status(:delete, room_id, {:ok, %{status: 404}}) do
    Logger.info("Zoom meeting already deleted", room_ref: Redactor.fingerprint(room_id))
    :ok
  end

  defp verb_status(_verb, _room_id, _response), do: :default

  # Zoom answers a request whose token was granted before a scope was added
  # with code 4711. Retrying cannot widen an existing grant — only the user
  # re-consenting can — so flag the integration and return a reason callers can
  # discard on rather than burning their whole retry budget.
  defp scope_rejection({:ok, %{status: status, body: body}}, config, verb) do
    if Scopes.rejection?(body) do
      operation = verb_operation(verb)

      Logger.error("Zoom rejected the request for missing scope",
        operation: operation,
        status: status
      )

      Reauth.flag_missing_scope(config, operation)
      {:error, :insufficient_scope}
    else
      :default
    end
  end

  defp scope_rejection(_response, _config, _verb), do: :default

  defp verb_operation(:patch), do: :update
  defp verb_operation(:delete), do: :delete

  defp api_options(opts), do: [label: "Zoom", detail: &Payload.error_detail/1] ++ opts

  defp zoom_oauth_helper do
    AppEnv.get_env(:tymeslot, :zoom_oauth_helper, ZoomOAuthHelper)
  end
end
