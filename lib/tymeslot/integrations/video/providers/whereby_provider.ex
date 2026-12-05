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

  A Whereby room lives from its creation until an hour after the `endDate`
  the creating request names, and Whereby deletes it within the following 24
  hours. That date cannot be moved once the room exists and there is no update
  endpoint, so it is set `@room_lifetime_days` past the booking's scheduled
  end — far past any reschedule a booking is likely to take — rather than at
  the meeting's own end. Whereby removes the room itself, so this provider
  declares no `:deleted_after_meeting` room behaviour and the daily retention
  scan never touches its rooms. A cancellation still deletes the room
  immediately, since that takes away any way into the call.

  ## Rate limiting

  Whereby meters points per minute (a read costs 1, a write 3, a delete 2) and
  answers a throttled request with 429. That is reported as
  `{:http_error, 429, _}`, which the circuit breaker and the room job already
  treat as a transient outage; nothing here retries on its own.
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
  alias Tymeslot.Integrations.Video.Providers.ProviderBehaviour
  alias Tymeslot.Integrations.Video.RoomData

  @api_base_url "https://api.whereby.dev/v1"

  # How long past the booking's scheduled end the room stays alive. It cannot
  # be moved later, so it is left far beyond any reschedule rather than at the
  # meeting's own end.

  @room_lifetime_days 30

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
  `:invalid_api_key` when the server refused the key (HTTP 401) and
  `:unreachable` for everything else. The tag is derived from the raw HTTP
  status here, where it is still unambiguous; `message` is display text and
  nothing may branch on it. The web layer maps the tag to a form field
  (`TymeslotWeb.Helpers.IntegrationProviders.reason_to_form_errors/1`) and
  renders only the message — the same split MiroTalk applies.
  """
  @spec perform_connection_test(%{required(:api_key) => String.t()}) ::
          {:ok, String.t()} | {:error, {:invalid_api_key | :unreachable, String.t()}}
  @impl ProviderBehaviour
  def perform_connection_test(config) do
    case validate_config(config) do
      :ok -> test_api_connection(Map.fetch!(config, :api_key))
      {:error, message} -> {:error, {:unreachable, message}}
    end
  end

  defp test_api_connection(api_key) do
    url = @api_base_url <> "/meetings?limit=1"

    response = Config.http_client_module().get(url, request_headers(api_key), @request_options)

    response
    |> ApiResponse.handle_tagged(label: "Whereby", custom: &connection_status/1)
    |> connection_result()
  end

  # Every status is either named below or reported as unexpected, so no status
  # counts as success: a connection test answers with a sentence for the
  # organiser, never a decoded body.
  defp connection_status({:ok, %{status: 200}}),
    do: {:ok, dgettext("integrations_video", "Connection successful - API key is valid")}

  # A 403 is not the server calling the key invalid — Whereby answers an
  # unauthorised request with 401, so a 403 points at the request or the
  # account's entitlements, which the generic status below reports.
  defp connection_status({:ok, %{status: 401}}),
    do:
      {:error,
       {:invalid_api_key,
        dgettext("integrations_video", "Authentication failed - Please check your API key")}}

  defp connection_status(_response), do: :default

  # The custom classifier above tags the refused key directly; pass it
  # through unchanged so the web layer can point at the API key field.
  defp connection_result({:error, {:invalid_api_key, _message}} = result), do: result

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

  defp connection_result({:error, {:rate_limited, _seconds}}),
    do:
      {:error,
       {:unreachable,
        dgettext("integrations_video", "Rate limited by Whereby - Please try again shortly")}}

  defp connection_result({:error, reason}) when is_exception(reason),
    do: {:error, {:unreachable, transport_message(reason)}}

  defp connection_result({:error, reason}),
    do: {:error, {:unreachable, LogFormat.reason(reason)}}

  defp transport_message(%Mint.TransportError{reason: :nxdomain}),
    do: dgettext("integrations_video", "Domain not found - Please try again later")

  defp transport_message(%Mint.TransportError{reason: :timeout}),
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

  # No `update_meeting_room/2`: the API has no way to move a room's `endDate`
  # after creation and a room's URL never changes, so a reschedule changes only
  # the booking and the stored links stay valid while the room lives. Leaving
  # the callback unimplemented keeps `rooms_updated_on_reschedule?/1` false,
  # like Jitsi and kMeet; `ProviderAdapter.update_meeting_room/3` logs the
  # missing callback and treats the call as a no-op.
  @doc """
  Deletes a Whereby meeting room on cancellation.

  The endpoint is idempotent: a room the provider no longer has (already
  deleted, or expired an hour past its `endDate`) answers 404 and counts as
  done, so cancellation stays idempotent. A 401 means the stored key no longer
  works and is reported rather than retried.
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
         {:ok, end_date} <- room_end_date(config),
         {:ok, meeting} <- request_meeting_creation(api_key, end_date),
         {:ok, room_url} <- require_room_url(meeting) do
      {:ok,
       %RoomData{
         room_id: meeting["meetingId"] || room_url,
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

  defp room_end_date(config) do
    end_time =
      case Map.get(config, :event_details) do
        %{end_time: %DateTime{} = end_time} -> end_time
        _other -> Map.get(config, :meeting_end_time)
      end

    case end_time do
      %DateTime{} = end_time ->
        end_date = DateTime.add(end_time, @room_lifetime_days * 86_400, :second)

        {:ok, DateTime.to_iso8601(end_date)}

      _other ->
        # A booking always carries a scheduled end by the time its room is
        # made; reaching this means a caller sent no meeting attributes at
        # all, which no room can be built for.
        {:error, :meeting_end_time_missing}
    end
  end

  defp request_meeting_creation(api_key, end_date) do
    payload =
      Jason.encode!(%{
        # `normal` rooms are Whereby's default and fit up to four
        # participants, which is what a scheduled call is.
        "roomMode" => "normal",
        "roomNamePattern" => "human-short",
        "isLocked" => false,
        "endDate" => end_date,
        "fields" => ["hostRoomUrl"]
      })

    response =
      Config.http_client_module().post(
        @api_base_url <> "/meetings",
        payload,
        request_headers(api_key),
        @request_options
      )

    ApiResponse.handle_tagged(response, label: "Whereby", success: [201])
  end

  # A 201 whose body carries no room URL is not a usable room: persisting it
  # would attach an empty room to the booking. Treat it as a failed creation
  # so the caller can retry or surface the failure.
  defp require_room_url(meeting) when is_map(meeting) do
    case presence(meeting["roomUrl"]) do
      nil ->
        Logger.error("Whereby API returned no room URL",
          response_keys: meeting |> Map.keys() |> Enum.sort()
        )

        {:error, :invalid_room_response}

      room_url ->
        {:ok, room_url}
    end
  end

  defp require_room_url(_other) do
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

        _other ->
          :default
      end
    end

    ApiResponse.handle_tagged(response, label: "Whereby", success: [], custom: custom)
  end

  defp request_headers(api_key),
    do: [HttpAuth.bearer(api_key || ""), {"Content-Type", "application/json"}]

  defp presence(nil), do: nil
  defp presence(""), do: nil
  defp presence(value), do: value
end
