defmodule Tymeslot.Integrations.Calendar.Google.PushChannel do
  @moduledoc """
  Manages Google Calendar push notification channel subscriptions.

  Subscribes the integration to calendar change notifications via Google's
  watch API and persists the channel's identifier, expiry, and secret. This
  module has no responsibility for the event cache or for seeding sync tokens
  — both of those happen in `Tymeslot.Workers.SyncGoogleCalendarWorker` via
  the `bootstrap_sync/1` path, which works independently of whether a push
  channel has been subscribed.

  Push subscription is a bonus on top of polling: it only fires on deployments
  that expose a public webhook URL. Self-hosted deployments without one still
  get correct sync via the Oban fallback sweep.

  Google offers no way to extend a channel, so every registration opens a new
  one. The channel it supersedes is stopped once the new one is stored, and a
  disconnected integration's channel is stopped with `stop_push_channel/1`.
  Stopping is best-effort: a channel left running expires on its own, and its
  notifications are rejected because they match no stored channel id, so a
  failed stop is logged and never fails the caller.
  """

  require Logger

  alias Ecto.UUID
  alias Tymeslot.AppEnv
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationWebhookQueries
  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Integrations.Calendar.Defaults
  alias Tymeslot.Integrations.Calendar.Google.CalendarAPI
  alias Tymeslot.Integrations.Calendar.HTTP
  alias Tymeslot.Integrations.Calendar.Tokens

  @doc """
  Subscribes the integration to Google Calendar push notifications and persists
  the channel state. Requires `:webhook_base_url` to be configured — callers
  that may run without one should guard the call.
  """
  @spec register_push_channel(CalendarIntegrationSchema.t()) ::
          {:ok, CalendarIntegrationSchema.t()}
          | {:error, :webhook_base_url_not_configured}
          | {:error, :circuit_open}
          | CalendarAPI.api_error()
  def register_push_channel(%CalendarIntegrationSchema{} = integration) do
    case AppEnv.get_env(:tymeslot, :webhook_base_url) do
      nil ->
        {:error, :webhook_base_url_not_configured}

      webhook_base_url ->
        do_register_push_channel(integration, webhook_base_url)
    end
  end

  @doc """
  Stops the integration's stored push channel at Google, so that it no longer
  sends notifications: the channel a new registration supersedes, and the
  channel of an integration being disconnected.

  Best-effort: always returns `:ok`. A failure is logged, and the channel then
  runs until it expires.
  """
  @spec stop_push_channel(CalendarIntegrationSchema.t()) :: :ok
  def stop_push_channel(
        %CalendarIntegrationSchema{
          google_channel_id: channel_id,
          google_channel_resource_id: resource_id
        } = integration
      )
      when is_binary(channel_id) and is_binary(resource_id) do
    result =
      Tokens.with_access_token(integration, &CalendarAPI.refresh_token/1, fn token ->
        stop_channel(token, channel_id, resource_id)
      end)

    log_stop_result(result, integration)
  end

  def stop_push_channel(%CalendarIntegrationSchema{}), do: :ok

  # --- Private helpers ---

  defp do_register_push_channel(integration, webhook_base_url) do
    calendar_id = Defaults.booking_calendar_id(integration)
    channel_id = UUID.generate()
    channel_secret = Base.url_encode64(:crypto.strong_rand_bytes(32))

    Tokens.with_access_token(integration, &CalendarAPI.refresh_token/1, fn token ->
      with {:ok, channel_attrs} <-
             subscribe_to_calendar_events(
               token,
               calendar_id,
               channel_id,
               channel_secret,
               webhook_base_url
             ),
           {:ok, updated} <- persist_push_channel(integration, channel_attrs) do
        # `integration` still names the channel this one supersedes. Stopping
        # it only after the new one is stored leaves no gap in which Google
        # pushes to a channel the webhook would reject.
        stop_push_channel(integration)
        keep_or_replace(updated, calendar_id, webhook_base_url)
      end
    end)
  end

  # Bookings can move to another calendar while Google answers. The channel just
  # stored then watches the one they left, and another takes its place.
  defp keep_or_replace(updated, watched_id, webhook_base_url) do
    if Defaults.booking_calendar_id(updated) == watched_id,
      do: {:ok, updated},
      else: do_register_push_channel(updated, webhook_base_url)
  end

  defp stop_channel(token, channel_id, resource_id) do
    CalendarCircuitBreaker.call(:google, fn ->
      CalendarAPI.make_request_with_body(
        :post,
        "/channels/stop",
        token,
        %{"id" => channel_id, "resourceId" => resource_id},
        http_options: HTTP.push_stop_http_options()
      )
    end)
  end

  # Google answers 404 for a channel that has already expired or been
  # stopped, which is the outcome a stop wants.
  defp log_stop_result({:ok, _response}, _integration), do: :ok
  defp log_stop_result({:error, :not_found, _message}, _integration), do: :ok

  defp log_stop_result(error, integration) do
    Logger.warning("Failed to stop Google Calendar push channel; it will run until it expires",
      calendar_integration_id: integration.id,
      error: LogFormat.reason(error)
    )

    :ok
  end

  defp subscribe_to_calendar_events(
         token,
         calendar_id,
         channel_id,
         channel_secret,
         webhook_base_url
       ) do
    body = %{
      "id" => channel_id,
      "token" => channel_secret,
      "type" => "web_hook",
      "address" => "#{webhook_base_url}/webhooks/google-calendar"
    }

    result =
      CalendarCircuitBreaker.call(:google, fn ->
        CalendarAPI.make_request_with_body(
          :post,
          "/calendars/#{HTTP.segment(calendar_id)}/events/watch",
          token,
          body
        )
      end)

    case result do
      {:ok, response} when is_map(response) ->
        resource_id = response["resourceId"]

        expires_at =
          case response["expiration"] do
            nil ->
              # Default to 7 days if Google omits expiration
              DateTime.truncate(DateTime.add(DateTime.utc_now(), 7 * 24 * 3600, :second), :second)

            expiration_ms ->
              expiration_ms
              |> to_integer()
              |> DateTime.from_unix!(:millisecond)
              |> DateTime.truncate(:second)
          end

        {:ok,
         %{
           google_channel_id: channel_id,
           google_channel_resource_id: resource_id,
           google_channel_expires_at: expires_at,
           google_channel_secret: channel_secret
         }}

      {:ok, error} ->
        error

      {:error, :circuit_open} = error ->
        error

      {:error, _reason, _msg} = error ->
        error
    end
  end

  defp persist_push_channel(integration, attrs) do
    case CalendarIntegrationWebhookQueries.update_push_channel(integration, attrs) do
      {:ok, updated} -> {:ok, updated}
      {:error, changeset} -> {:error, {:db_error, changeset}}
    end
  end

  defp to_integer(v) when is_integer(v), do: v
  defp to_integer(v) when is_binary(v), do: String.to_integer(v)
end
