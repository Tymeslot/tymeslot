defmodule Tymeslot.Integrations.Video.Providers.WherebyProvider do
  @moduledoc """
  Whereby Embedded video conferencing provider.

  Whereby is a hosted service addressed by one account API key, created in the
  "Configure" section of the Whereby Embedded dashboard: every request carries
  `Authorization: Bearer <key>`, there is no OAuth grant and no per-organiser
  account, so the duplicate check allows one Whereby integration per user.

  Every booking gets its own transient room through
  `POST https://api.whereby.dev/v1/meetings`. The attendee joins `roomUrl`
  without an account; the organiser is handed `hostRoomUrl`, which carries the
  room key that makes them the host. A guest joining from a link they were sent
  or from a calendar event's "Join video call" line takes the plain `roomUrl`
  as well, so `shared_join_url/2` is not implemented.

  ## The room's lifetime

  Whereby deletes a room shortly after the `endDate` its creation named, and
  has no call that moves that date. A booking can be rescheduled by months and
  a recurring calendar event may never end, so the date is set
  `@room_lifetime_days` ahead, whatever the meeting's own time, and Tymeslot
  deletes the room itself: on cancellation, with its calendar event, or some
  days after the meeting (`:deleted_after_meeting` in `ProviderConfig`).

  ## Refusals

  A 401 means the key was revoked. From any call, the connection test
  included, it flags the saved integration for reconnection; a room call
  reports it as `:unauthorized`, which no job retries. Whereby meters
  requests per minute and answers a throttled one with 429, reported as
  `:rate_limited`, which the room jobs wait out.
  """

  @behaviour Tymeslot.Integrations.Video.Providers.ProviderBehaviour

  use Gettext, backend: TymeslotWeb.Gettext

  require Logger

  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.HTTPClient
  alias Tymeslot.Infrastructure.Logging.{LogFormat, Redactor}
  alias Tymeslot.Integrations.Shared.ApiResponse
  alias Tymeslot.Integrations.Shared.HttpAuth
  alias Tymeslot.Integrations.Shared.ProviderConfigHelper
  alias Tymeslot.Integrations.Video.NeedsReauth
  alias Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  alias Tymeslot.Integrations.Video.RoomData

  @api_base_url "https://api.whereby.dev/v1"

  # Ten years: beyond any reschedule, and any series still in use.
  @room_lifetime_days 3650

  @request_options [receive_timeout: 15_000, request_timeout: 15_000, redirect: false]

  @doc """
  The fixed Whereby API host, for the connect form's locked field.
  """
  @spec api_host() :: String.t()
  def api_host, do: @api_base_url

  @impl ProviderBehaviour
  def connection_test_bucket, do: :whereby

  @impl ProviderBehaviour
  def config_schema do
    %{
      api_key: %{
        type: :string,
        required: true,
        description: "API key from your Whereby Embedded dashboard (Configure section)"
      }
    }
  end

  # Structural validation only, in line with every other video provider: the
  # callers that need connectivity (`Video.Connection.probe/3`,
  # `ProviderAdapter.create_meeting_room/2`) invoke `validate_config/1` first
  # and then the function that talks to the API.
  @impl ProviderBehaviour
  def validate_config(config) do
    ProviderConfigHelper.validate_required_fields(config, [:api_key])
  end

  @doc """
  Tests the connection to the Whereby API by listing one meeting — the
  cheapest read the API offers, an authenticated request the key either
  answers or refuses.

  Pure I/O — the caller (`Tymeslot.Integrations.Video.Connection`) decides
  whether and to whom the test is rate-limited.

  Failures come back tagged, `{:error, {tag, message}}`, with
  `:invalid_api_key` when the server refused the key (HTTP 401), `:throttled`
  when it is rate limiting the account (HTTP 429) and `:unreachable` for
  everything else. The tag is derived from the raw HTTP
  status here, where it is still unambiguous; `message` is display text and
  nothing may branch on it. The web layer maps the tag to a form field
  (`TymeslotWeb.Helpers.IntegrationProviders.reason_to_form_errors/1`) and
  renders only the message — the same split MiroTalk applies.
  """
  @spec perform_connection_test(%{required(:api_key) => String.t()}) ::
          {:ok, String.t()} | {:error, {:invalid_api_key | :throttled | :unreachable, String.t()}}
  @impl ProviderBehaviour
  def perform_connection_test(config) do
    case validate_config(config) do
      :ok -> test_api_connection(config)
      {:error, message} -> {:error, {:unreachable, message}}
    end
  end

  defp test_api_connection(config) do
    url = @api_base_url <> "/meetings?limit=1"

    response =
      Config.http_client_module().get(url, request_headers(config.api_key), @request_options)

    response
    |> ApiResponse.handle_tagged(label: "Whereby", custom: &connection_status(&1, config))
    |> connection_result()
  end

  # A 200 answers with a sentence for the organiser, never the decoded body.
  defp connection_status({:ok, %{status: 200}}, _config),
    do: {:ok, dgettext("integrations_video", "Connection successful - API key is valid")}

  # A 403 is not the server calling the key invalid — Whereby answers an
  # unauthorised request with 401, so a 403 points at the request or the
  # account's entitlements, which the generic status below reports.
  defp connection_status({:ok, %{status: 401}}, config) do
    flag_rejected_key(config)

    {:error,
     {:invalid_api_key,
      dgettext("integrations_video", "Authentication failed - Please check your API key")}}
  end

  defp connection_status({:ok, %{status: 429}}, _config),
    do:
      {:error,
       {:throttled,
        dgettext("integrations_video", "Rate limited by Whereby - Please try again shortly")}}

  defp connection_status(_response, _config), do: :default

  # Tagged by `connection_status/2` already.
  defp connection_result({:error, {tag, _message}} = result)
       when tag in [:invalid_api_key, :throttled],
       do: result

  defp connection_result({:ok, _meetings}),
    do: {:ok, dgettext("integrations_video", "Connection successful - API key is valid")}

  defp connection_result({:error, {:http_error, status, _message}}) when status >= 500,
    do:
      {:error,
       {:unreachable,
        dgettext(
          "integrations_video",
          "Whereby server error (status %{status}) - Please try again later",
          status: status
        )}}

  defp connection_result({:error, {:http_error, status, _message}}),
    do:
      {:error,
       {:unreachable,
        dgettext(
          "integrations_video",
          "Unexpected response (status %{status}) - Please verify your API key",
          status: status
        )}}

  defp connection_result({:error, reason}) when is_exception(reason),
    do: {:error, {:unreachable, transport_message(reason)}}

  defp connection_result({:error, reason}),
    do: {:error, {:unreachable, LogFormat.reason(reason)}}

  defp transport_message(%Req.TransportError{reason: :nxdomain}),
    do: dgettext("integrations_video", "Domain not found - Please try again later")

  defp transport_message(%Req.TransportError{reason: :timeout}),
    do: dgettext("integrations_video", "Connection timed out - Please try again later")

  defp transport_message(exception),
    do:
      dgettext("integrations_video", "Connection failed: %{reason}",
        reason: Exception.message(exception)
      )

  @impl ProviderBehaviour
  def create_meeting_room(config) do
    Logger.info("Creating Whereby meeting room")

    case create_room(config) do
      {:ok, room_data} ->
        Logger.info("Successfully created Whereby meeting room",
          room_ref: Redactor.fingerprint(room_data.room_id)
        )

        {:ok, room_data}

      {:error, reason} = error ->
        Logger.error("Failed to create Whereby meeting room",
          error: LogFormat.reason(reason)
        )

        error
    end
  end

  # The slowest creation is one POST at the module's timeouts.
  @impl ProviderBehaviour
  def room_creation_budget_ms, do: HTTPClient.request_budget_ms(:post, @request_options)

  @impl ProviderBehaviour
  def create_join_url(room_data, participant_name, participant_email, role, _meeting_time) do
    cond do
      role == "organizer" and is_binary(room_data.provider_data[:host_room_url]) ->
        {:ok, room_data.provider_data[:host_room_url]}

      role == "organizer" ->
        # A response without the requested hostRoomUrl still leaves the plain
        # room URL to hand the organiser; they just join as a participant.
        {:ok, room_data.meeting_url}

      participant_name == "" or participant_email == "" ->
        {:error, :invalid_parameters}

      true ->
        {:ok, room_data.meeting_url}
    end
  end

  @impl ProviderBehaviour
  def extract_room_id(meeting_url) when is_binary(meeting_url) and meeting_url != "" do
    case URI.parse(meeting_url) do
      %URI{host: host, path: path}
      when is_binary(host) and is_binary(path) and path != "" ->
        path
        |> String.split("/")
        |> Enum.reject(&(&1 == ""))
        |> List.last()

      _other ->
        nil
    end
  end

  def extract_room_id(_meeting_url), do: nil

  @impl ProviderBehaviour
  def build_config(integration, decrypted, _opts) do
    %{
      api_key: decrypted.api_key,
      integration_id: integration.id,
      user_id: integration.user_id
    }
  end

  @impl ProviderBehaviour
  def credential_spec do
    %{
      required: [],
      credential_pairs: [{:api_key, :api_key_encrypted}],
      url_fields: []
    }
  end

  # No `update_meeting_room/2`: the room holds neither the meeting's time nor
  # its name, so a reschedule has nothing to send.
  @doc """
  Deletes a Whereby meeting room.

  The endpoint is idempotent: a room the provider no longer has (already
  deleted, or expired) counts as done.
  """
  # A stored key that no longer decrypts arrives as nil here, matching the
  # local refusal a needs_reauth integration gets in every other callback.
  @impl ProviderBehaviour
  def delete_meeting_room(_room_id, %{api_key: api_key}) when api_key in [nil, ""],
    do: {:error, :unauthorized}

  def delete_meeting_room(room_id, config) when is_binary(room_id) and room_id != "" do
    Logger.info("Deleting Whereby meeting room", room_ref: Redactor.fingerprint(room_id))

    case delete_room(room_id, config) do
      :ok ->
        Logger.info("Successfully deleted Whereby meeting room",
          room_ref: Redactor.fingerprint(room_id)
        )

        :ok

      {:error, reason} = error ->
        Logger.error("Failed to delete Whereby meeting room",
          room_ref: Redactor.fingerprint(room_id),
          error: LogFormat.reason(reason)
        )

        error
    end
  end

  # ----- Private -----

  @spec create_room(map()) :: {:ok, RoomData.t()} | {:error, term()}
  defp create_room(config) do
    api_key = Map.get(config, :api_key)

    with :ok <- validate_config(config),
         {:ok, meeting} <- request_meeting_creation(api_key, config),
         {:ok, meeting_id, room_url} <- require_room(meeting) do
      {:ok,
       %RoomData{
         room_id: meeting_id,
         meeting_url: room_url,
         provider_data: %{
           host_room_url: presence(meeting["hostRoomUrl"]),
           meeting_end_date: meeting["endDate"],
           created_at: DateTime.utc_now()
         },
         provider_config: config
       }}
    end
  end

  defp request_meeting_creation(api_key, config) do
    end_date = DateTime.add(DateTime.utc_now(:second), @room_lifetime_days, :day)

    payload =
      Jason.encode!(%{
        # A `normal` room admits four people, and guests can join a booking
        # after its room exists, when the mode can no longer be changed.
        "roomMode" => "group",
        # The room is unlocked, so its name is all that keeps strangers out.
        "roomNamePattern" => "uuid",
        "isLocked" => false,
        "endDate" => DateTime.to_iso8601(end_date),
        "fields" => ["hostRoomUrl"]
      })

    response =
      Config.http_client_module().post(
        @api_base_url <> "/meetings",
        payload,
        request_headers(api_key),
        @request_options
      )

    ApiResponse.handle_tagged(response,
      label: "Whereby",
      success: [201],
      custom: &refusal(&1, config)
    )
  end

  # Without its URL nobody can join the room, and without its id Tymeslot can
  # never delete it, so a 201 lacking either is a failed creation the caller
  # can retry or surface.
  defp require_room(meeting) when is_map(meeting) do
    case {presence(meeting["meetingId"]), presence(meeting["roomUrl"])} do
      {meeting_id, room_url} when is_binary(meeting_id) and is_binary(room_url) ->
        {:ok, meeting_id, room_url}

      _incomplete ->
        Logger.error("Whereby API returned no room URL or meeting id",
          response_keys: meeting |> Map.keys() |> Enum.sort()
        )

        {:error, :invalid_room_response}
    end
  end

  defp require_room(_other) do
    Logger.error("Whereby API returned a non-object JSON body")
    {:error, :invalid_room_response}
  end

  defp delete_room(room_id, config) do
    api_key = Map.get(config, :api_key)

    response =
      Config.http_client_module().delete(
        @api_base_url <> "/meetings/" <> URI.encode_www_form(room_id),
        request_headers(api_key),
        @request_options
      )

    custom = fn response ->
      case response do
        {:ok, %{status: status}} when status in [204, 200] ->
          :ok

        {:ok, %{status: 404}} ->
          Logger.info("Whereby meeting already deleted",
            room_ref: Redactor.fingerprint(room_id)
          )

          :ok

        other ->
          refusal(other, config)
      end
    end

    ApiResponse.handle_tagged(response, label: "Whereby", success: [], custom: custom)
  end

  defp refusal({:ok, %{status: 401}}, config) do
    flag_rejected_key(config)
    {:error, :unauthorized}
  end

  defp refusal({:ok, %{status: 429}}, _config), do: {:error, :rate_limited}
  defp refusal(_response, _config), do: :default

  # Only a saved integration can be flagged. A key tested before it is saved
  # has no row; its caller shows the refusal on the form.
  defp flag_rejected_key(%{integration_id: id} = config) when is_integer(id) do
    NeedsReauth.flag(config,
      label: "Whereby",
      event: "whereby_api_key_rejected",
      message:
        dgettext_noop(
          "integrations_video",
          "Whereby refused the API key. Edit this integration and enter a new API key."
        )
    )
  end

  defp flag_rejected_key(_config), do: :ok

  defp request_headers(api_key),
    do: [HttpAuth.bearer(api_key || ""), {"Content-Type", "application/json"}]

  defp presence(nil), do: nil
  defp presence(""), do: nil
  defp presence(value), do: value
end
