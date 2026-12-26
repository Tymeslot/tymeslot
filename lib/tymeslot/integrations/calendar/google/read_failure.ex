defmodule Tymeslot.Integrations.Calendar.Google.ReadFailure do
  @moduledoc """
  One classification for a failed read of a Google booking calendar, whether the
  delta or the bootstrap failed: the reasons a caller acts on are named, the
  client's three-element errors flattened, anything else kept to be retried.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Shared.FailureLevel

  @failures [
    :unauthorized,
    :oauth_client_rejected,
    :booking_calendar_missing,
    :not_a_calendar_user,
    :circuit_open
  ]

  @typedoc """
  The failures a caller is expected to interpret: Google rejected the
  credentials, or this deployment's OAuth app rather than them, the booking
  calendar is gone, the account has no Google Calendar, the breaker is open, or
  a listing ran past the page limit.
  """
  @type t ::
          :unauthorized
          | :oauth_client_rejected
          | :booking_calendar_missing
          | :not_a_calendar_user
          | :circuit_open
          | {:too_many_pages, String.t()}

  @doc "Logs the failed read of `integration` and names it for the caller."
  @spec settle(CalendarIntegrationSchema.t(), :delta | :bootstrap, tuple()) ::
          {:error, t() | term()}
  def settle(integration, phase, failure) do
    case classify(failure) do
      {:error, reason} = error when reason in @failures ->
        Logger.warning("Google Calendar read failed",
          calendar_integration_id: integration.id,
          phase: phase,
          reason: reason
        )

        error

      {:error, {:too_many_pages, message}} = error ->
        Logger.error("Google Calendar read exceeded pagination limit",
          calendar_integration_id: integration.id,
          phase: phase,
          error: message
        )

        error

      # The level comes from `failure`: `classify/1` keeps only the message of
      # a reason nobody acts on.
      {:error, reason} = error ->
        Logger.log(FailureLevel.of(failure), "Google Calendar read failed",
          calendar_integration_id: integration.id,
          phase: phase,
          error: LogFormat.reason(reason)
        )

        error
    end
  end

  defp classify({:error, :unauthorized, _message}), do: {:error, :unauthorized}
  defp classify({:error, :oauth_client_rejected, _message}), do: {:error, :oauth_client_rejected}
  defp classify({:error, :not_found, _message}), do: {:error, :booking_calendar_missing}
  defp classify({:error, :not_a_calendar_user, _message}), do: {:error, :not_a_calendar_user}
  defp classify({:error, :circuit_open}), do: {:error, :circuit_open}
  defp classify({:error, :too_many_pages, message}), do: {:error, {:too_many_pages, message}}
  defp classify({:error, _type, reason}), do: {:error, reason}
  defp classify({:error, reason}), do: {:error, reason}
end
