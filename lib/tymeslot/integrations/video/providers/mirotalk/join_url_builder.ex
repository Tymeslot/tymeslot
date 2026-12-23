defmodule Tymeslot.Integrations.Video.Providers.MiroTalk.JoinUrlBuilder do
  @moduledoc """
  Builds join URLs for MiroTalk P2P video conferencing sessions.

  They come from the MiroTalk `/api/v1/join` endpoint: the server signs a
  join token with a key only it holds, so one cannot be built here.
  """

  require Logger

  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Logging.Redactor
  alias Tymeslot.Integrations.Shared.ApiResponse
  alias Tymeslot.Integrations.Video.Providers.MiroTalk.HttpHelpers
  alias Tymeslot.Integrations.Video.Providers.SsrfOptions

  @type config :: %{required(:api_key) => String.t(), required(:base_url) => String.t()}

  # ---------------------------------------------------------------------------
  # API-based join URL generation
  # ---------------------------------------------------------------------------

  @doc """
  Creates a join URL by calling the MiroTalk `/api/v1/join` endpoint.
  """
  @spec create_join_url_via_api(config(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def create_join_url_via_api(config, room_id, participant_name, _participant_email, role) do
    base_url = Map.get(config, :base_url)

    headers = [
      {"authorization", Map.get(config, :api_key)},
      {"Content-Type", "application/json"}
    ]

    mirotalk_role = map_role(role)

    body =
      Jason.encode!(%{
        room: room_id,
        name: sanitize_input(participant_name),
        role: mirotalk_role,
        avatar: false,
        audio: true,
        video: true,
        screen: mirotalk_role == "admin",
        hide: false,
        notify: true
      })

    handle_join_api_response(
      HttpHelpers.try_https_then_http(base_url, "/api/v1/join", fn url ->
        Config.http_client_module().post(url, body, headers, SsrfOptions.request_options())
      end)
    )
  end

  # ---------------------------------------------------------------------------
  # Input sanitisation
  # ---------------------------------------------------------------------------

  @doc """
  Sanitises user input by stripping potentially dangerous characters.
  """
  @spec sanitize_input(String.t()) :: String.t()
  def sanitize_input(text) when is_binary(text) do
    text
    |> String.replace(~r/[^\p{L}\p{N} .\-_'@]/u, "")
    |> String.slice(0, 64)
  end

  @spec sanitize_input(term()) :: String.t()
  def sanitize_input(_non_string), do: ""

  # ---------------------------------------------------------------------------
  # API response handling
  # ---------------------------------------------------------------------------

  defp handle_join_api_response(http_result) do
    case ApiResponse.handle_tagged(http_result, label: "MiroTalk join", success: [200]) do
      {:ok, response} ->
        extract_join_url(response)

      {:error, {:http_error, _status, _message}} = error ->
        error

      {:error, reason} ->
        Logger.error("Failed to call MiroTalk join API", reason: Redactor.redact(reason))
        {:error, reason}
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp extract_join_url(response) do
    if response["join"] do
      {:ok, response["join"]}
    else
      Logger.error("MiroTalk API response missing 'join' field",
        response: LogFormat.reason(response)
      )

      {:error, :missing_join_url}
    end
  end

  defp map_role("organizer"), do: "admin"
  defp map_role(_other), do: "guest"
end
