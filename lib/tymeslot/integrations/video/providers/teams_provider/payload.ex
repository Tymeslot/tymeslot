defmodule Tymeslot.Integrations.Video.Providers.TeamsProvider.Payload do
  @moduledoc """
  Pure request and response helpers for the Microsoft Teams provider.

  A Teams meeting is a Microsoft Graph calendar event with an online meeting
  attached, so every request here is an event write: a new event for a room of
  its own, an online meeting switched on for the booking's own event, or the
  title and times of an existing event moved. None of these functions perform
  I/O; they are the side-effect-free slice of
  `Tymeslot.Integrations.Video.Providers.TeamsProvider`.
  """

  alias Tymeslot.Integrations.Shared.GraphTransactionId
  alias Tymeslot.Integrations.Shared.MicrosoftConfig
  alias Tymeslot.Integrations.Video.EventDetails

  @type window :: %{
          subject: String.t() | nil,
          start_time: DateTime.t(),
          end_time: DateTime.t()
        }

  # Used only when a new event has no title of its own: the times, unlike a
  # title, have no safe stand-in (see `event_window/1`).
  @fallback_subject "Scheduled Meeting"

  @doc """
  The title and times the provider's event must carry, read from `config`
  (see `EventDetails.from_provider_config/1`). The title is `nil` when
  `config` gives none: a new event then takes a generic one, and a moved event
  keeps the title it has, as a calendar grid event's room does, whose update
  carries only its times.

  Missing or unreadable times are refused rather than made up. An event
  written at a guessed time sits in the organiser's calendar looking like a
  booking nobody made, and deleting it looks like cancelling one.
  """
  @spec event_window(map()) :: {:ok, window()} | {:error, {:configuration_error, String.t()}}
  def event_window(config) do
    details = EventDetails.from_provider_config(config)

    with {:ok, start_time} <- to_datetime(details.start_time, :start_time),
         {:ok, end_time} <- to_datetime(details.end_time, :end_time) do
      {:ok,
       %{
         subject: details.summary,
         start_time: start_time,
         end_time: end_time
       }}
    end
  end

  @doc """
  The body of a new event that carries the Teams meeting itself, for a room
  that cannot live on the booking's own calendar event.

  With a `:creation_key` in `config`, which names this creation of the room,
  the body carries a `transactionId` (`GraphTransactionId`) made from the key,
  the integration and the times. The title is left out: a retry whose title
  changed meanwhile must still be answered with the event already written.
  """
  @spec new_event(window(), map()) :: map()
  def new_event(window, config) do
    window
    |> Map.update!(:subject, &(&1 || @fallback_subject))
    |> event_fields()
    |> Map.merge(online_meeting(config))
    |> put_transaction_id(window, config)
  end

  defp put_transaction_id(body, window, %{creation_key: key} = config) when is_binary(key) do
    create = {config[:integration_id], key, window.start_time, window.end_time}
    Map.put(body, :transactionId, GraphTransactionId.derive(create))
  end

  defp put_transaction_id(body, _window, _config), do: body

  @doc """
  The body that turns an existing event into a Teams meeting.

  Only the online meeting is asked for: the event belongs to the booking's
  calendar sync, which owns its title, times and attendees.
  """
  @spec online_meeting(map()) :: map()
  def online_meeting(config) do
    # A personal Microsoft account rejects the business provider, and Graph
    # picks the right consumer one when none is named.
    if personal_account?(config),
      do: %{isOnlineMeeting: true},
      else: %{isOnlineMeeting: true, onlineMeetingProvider: "teamsForBusiness"}
  end

  @doc """
  The body that moves an existing event to a booking's new title and times.
  A window with no title leaves the event's title as it is.
  """
  @spec event_fields(window()) :: map()
  def event_fields(%{subject: subject, start_time: start_time, end_time: end_time}) do
    times = %{
      start: %{dateTime: DateTime.to_iso8601(start_time), timeZone: "UTC"},
      end: %{dateTime: DateTime.to_iso8601(end_time), timeZone: "UTC"}
    }

    if subject, do: Map.put(times, :subject, subject), else: times
  end

  @doc """
  The path of the account's own event `event_id`, or, with a calendar in
  `config`, of the event in that calendar: one shared with the account, or
  one the event was moved to.

  Graph ids are base64-like and may carry `/`, `+` or `=`, which must not
  reach the path unescaped.
  """
  @spec event_path(String.t(), map()) :: String.t()
  def event_path(event_id, config \\ %{})

  def event_path(event_id, %{calendar_event_calendar_id: calendar_id})
      when is_binary(calendar_id) and calendar_id != "",
      do: "/me/calendars/#{segment(calendar_id)}/events/#{segment(event_id)}"

  def event_path(event_id, _config), do: "/me/events/#{segment(event_id)}"

  defp segment(id), do: URI.encode(id, &URI.char_unreserved?/1)

  @doc """
  The Teams join link on a Graph event, or `nil` when the event has none.
  """
  @spec join_url(map()) :: String.t() | nil
  def join_url(event) when is_map(event),
    do: get_in(event, ["onlineMeeting", "joinUrl"]) || event["onlineMeetingUrl"]

  defp to_datetime(%DateTime{} = datetime, _field),
    do: {:ok, DateTime.shift_zone!(datetime, "Etc/UTC")}

  defp to_datetime(_missing, field), do: missing_time(field)

  # Also reached by a date without a time (an all-day calendar grid event) or
  # a naive time, whose zone is unknown: neither can be placed in Graph's UTC
  # window without guessing.
  defp missing_time(field),
    do: {:error, {:configuration_error, "Teams meeting has no exact #{field}"}}

  defp personal_account?(config) do
    tenant_id = Map.get(config, :tenant_id)

    # The consumer tenant, or a tenant not yet known.
    tenant_id == MicrosoftConfig.consumer_tenant_id() or tenant_id == "common" or
      is_nil(tenant_id)
  end
end
