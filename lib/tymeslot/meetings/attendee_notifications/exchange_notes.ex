defmodule Tymeslot.Meetings.AttendeeNotifications.ExchangeNotes do
  @moduledoc """
  The notes an email to an Exchange event's guests states.

  The Exchange sync does not read an item's notes and leaves the cached
  event's description empty, so an email written from the cached event would
  tell the guests that the notes were removed. They are read from the server
  instead, in the job that needs them, and where that fails the guests are
  told what they were last told.

  A cached description that is not empty was written from the dashboard since
  the last sync, and stands. Every function here leaves an event of any other
  provider as it is.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.Events, as: CalendarEvents
  alias Tymeslot.Integrations.Calendar.ProviderConfig

  @doc """
  `event` with `notes` as its description, unless it has one of its own.
  """
  @spec put(map(), String.t() | nil) :: map()
  def put(event, notes), do: if(unread?(event), do: %{event | description: notes}, else: event)

  @doc """
  Where `read/2` finds `event`'s notes, as job arguments; `nil` when there is
  nothing to read, as the event's description has them.
  """
  @spec source(map()) :: map() | nil
  def source(event) do
    if unread?(event) do
      %{
        "integration_id" => event.calendar_integration_id,
        "item_id" => Map.get(event, :provider_event_id) || event.uid,
        "last_told" => last_told(event)
      }
    end
  end

  @doc """
  Whether `event` is an Exchange one without notes of its own, so that those on
  the server are not known.
  """
  @spec unread?(map()) :: boolean()
  def unread?(event), do: exchange?(event) and Map.get(event, :description) in [nil, ""]

  @doc "Whether `event` is an Exchange one, whose notes a sync leaves out."
  @spec exchange?(map()) :: boolean()
  def exchange?(event), do: ProviderConfig.ews?(Map.get(event, :provider))

  defp last_told(%{last_notified_state: %{"description" => description}}), do: description
  defp last_told(_never_told), do: nil

  @doc """
  The notes of the item `source` names, read from the server, or what its
  guests were last told when that fails. `nil` without a source.
  """
  @spec read(map() | nil, pos_integer()) :: String.t() | nil
  def read(nil, _user_id), do: nil

  def read(%{"integration_id" => integration_id, "item_id" => item_id} = source, user_id) do
    case CalendarEvents.fetch_exchange_notes(item_id, {integration_id, user_id}) do
      {:ok, notes} ->
        notes

      {:error, reason} ->
        Logger.warning("Could not read the notes of an Exchange event for its guests",
          calendar_integration_id: integration_id,
          reason: LogFormat.reason(reason)
        )

        source["last_told"]
    end
  end
end
