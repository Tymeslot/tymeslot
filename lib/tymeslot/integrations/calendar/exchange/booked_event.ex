defmodule Tymeslot.Integrations.Calendar.Exchange.BookedEvent do
  @moduledoc """
  Where a booking's Exchange item is once the server has none at the id the
  booking was given. A move to another calendar gives an item a new id and
  keeps its iCalendar UID, by which `Exchange.EventLookup` finds it.

  EWS does not report the UID on a create, so it is read back once for a
  booking's item (`ical_uid/2`) and kept on the booking. The cached row holds
  it too, but goes with the first sync that finds the item gone from its folder.
  """

  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Exchange.ClientConfig
  alias Tymeslot.Integrations.Calendar.Exchange.EventLookup
  alias Tymeslot.Integrations.Calendar.PermanentRefusal

  @series_members ~w(Occurrence Exception)

  @doc """
  The iCalendar UID of the item `item_id`, just created. nil when the server
  does not say: the item is written, and the booking is not to fail for this.
  """
  @spec ical_uid(ClientConfig.t(), String.t()) :: String.t() | nil
  def ical_uid(config, item_id) do
    case EventLookup.fetch_event(config, %{provider_event_id: item_id}) do
      {:ok, [%{provider_metadata: %{"ical_uid" => uid}} | _none]} -> uid
      _unknown -> nil
    end
  end

  @doc """
  Looks for the item of a booking made into the folder `booked_folder`, by the
  UID and around the `start` in `event_ref` (`EventLookup.find_moved_event/2`).
  Answers as `Tymeslot.Integrations.Calendar.MovedEvent.locate/1` does.

  An item in another person's calendar may be their own copy of it, and one
  the host made into a series has no one item to change: both are `:unknown`.
  Without a UID nothing can be looked for, and nothing tells an item that was
  moved from one that was deleted, which is `:unknown` too.
  """
  @spec locate(CalendarIntegrationSchema.t(), map(), String.t() | nil) ::
          {:moved, String.t(), String.t()} | :gone | :unknown | {:error, term()}
  def locate(integration, event_ref, booked_folder) do
    case EventLookup.find_moved_event(integration, event_ref) do
      {:ok, [event | _rest]} ->
        if own?(integration, event, booked_folder),
          do: {:moved, event.provider_event_id, event.provider_calendar_id},
          else: :unknown

      {:error, :not_found} ->
        :gone

      {:error, :unconfirmed} ->
        :unknown

      failure ->
        search_error(failure)
    end
  end

  defp own?(_integration, %{provider_metadata: %{"calendar_item_type" => type}}, _booked_folder)
       when type in @series_members,
       do: false

  defp own?(integration, event, booked_folder),
    do:
      owner_of(integration, event.provider_calendar_id) in [
        nil,
        owner_of(integration, booked_folder)
      ]

  # A folder the integration does not list is one of the login's own mailbox.
  defp owner_of(integration, folder) do
    case Enum.find(integration.calendar_list || [], &(&1.id == folder)) do
      nil -> nil
      listed -> CalendarEntry.owner_label(listed)
    end
  end

  # What the server would answer every time: a folder it does not let the login
  # read, a day in it too full to be listed, or a request it cannot serve.
  defp search_error({:error, :truncated}), do: {:error, :event_search_refused}
  defp search_error({:error, {:soap_fault, _message}}), do: {:error, :event_search_refused}

  defp search_error(failure) do
    case PermanentRefusal.mark(failure, :exchange) do
      {:error, {:refused, _reason}} -> {:error, :event_search_refused}
      passing -> passing
    end
  end
end
