defmodule Tymeslot.Integrations.Calendar.Google.CalendarAPIBehaviour do
  @moduledoc """
  Behaviour for Google Calendar API client.
  """

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema

  @type api_error ::
          {:error,
           :unauthorized
           # The token endpoint refused this deployment's own OAuth app.
           | :oauth_client_rejected
           # The token endpoint refused the refresh without naming a cause.
           | :token_refresh_refused
           | :not_found
           | :rate_limited
           | :not_a_calendar_user
           | :network_error
           # A 4xx the provider answered with a refusal of the request itself.
           | :refused
           | :malformed_response
           | :timeout
           | :server_error
           | :authentication_error
           | :gone
           # A create whose event id the calendar has already.
           | :already_exists
           # A listing walked past the paginator's page cap, which means the
           # provider is repeating a page token rather than advancing it.
           | :too_many_pages, String.t()}

  @callback list_calendars(CalendarIntegrationSchema.t()) ::
              {:ok, [map()]} | api_error()
  @callback list_events(CalendarIntegrationSchema.t(), String.t(), DateTime.t(), DateTime.t()) ::
              {:ok, [map()]} | api_error()
  @callback list_primary_events(CalendarIntegrationSchema.t(), DateTime.t(), DateTime.t()) ::
              {:ok, [map()]} | api_error()
  @callback create_event(CalendarIntegrationSchema.t(), String.t(), map()) ::
              {:ok, map()} | api_error()
  @callback update_event(CalendarIntegrationSchema.t(), String.t(), String.t(), map()) ::
              {:ok, map()} | api_error()
  @callback patch_event_colour(
              CalendarIntegrationSchema.t(),
              String.t(),
              String.t(),
              String.t() | nil
            ) ::
              {:ok, map()} | :ok | api_error()
  @callback patch_event(CalendarIntegrationSchema.t(), String.t(), String.t(), map()) ::
              {:ok, map()} | api_error()
  @callback insert_event(CalendarIntegrationSchema.t(), String.t(), map()) ::
              {:ok, map()} | api_error()
  @callback get_event(CalendarIntegrationSchema.t(), String.t(), String.t()) ::
              {:ok, map()} | api_error()
  @callback get_series_master(CalendarIntegrationSchema.t(), String.t(), String.t()) ::
              {:ok, map()} | api_error() | {:error, term()}
  @callback list_instances(
              CalendarIntegrationSchema.t(),
              String.t(),
              String.t(),
              DateTime.t(),
              DateTime.t()
            ) :: {:ok, [map()]} | {:error, :circuit_open} | api_error()
  @callback list_series_events(CalendarIntegrationSchema.t(), String.t(), String.t()) ::
              {:ok, [map()]} | api_error()
  @callback delete_event(CalendarIntegrationSchema.t(), String.t(), String.t()) ::
              :ok | api_error()
  @callback move_event(CalendarIntegrationSchema.t(), String.t(), String.t(), String.t()) ::
              {:ok, map()} | api_error()
  @callback refresh_token(CalendarIntegrationSchema.t()) ::
              {:ok, {String.t(), String.t(), DateTime.t()}} | api_error()
  @callback token_valid?(CalendarIntegrationSchema.t()) :: boolean()
  @callback list_events_incremental(CalendarIntegrationSchema.t()) ::
              {:ok, %{events: [map()], next_sync_token: String.t() | nil}}
              | {:error, :gone, String.t()}
              | api_error()
  @callback bootstrap_sync(CalendarIntegrationSchema.t()) ::
              {:ok, %{events: [map()], next_sync_token: String.t() | nil}}
              | api_error()
  @callback register_push_channel(CalendarIntegrationSchema.t()) ::
              {:ok, CalendarIntegrationSchema.t()}
              | {:error, :webhook_base_url_not_configured}
              | {:error, :circuit_open}
              | api_error()
end
