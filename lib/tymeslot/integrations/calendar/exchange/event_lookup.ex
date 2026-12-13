defmodule Tymeslot.Integrations.Calendar.Exchange.EventLookup do
  @moduledoc """
  Finds one event of an Exchange mailbox on the server, for the provider's
  `fetch_event/2` and `find_moved_event/2` (see
  `Tymeslot.Integrations.Calendar.Provider`).

  ## By the iCalendar UID, folder by folder

  EWS gives an item a new id when it moves to another folder, so an id the
  server no longer knows cannot tell a moved event from a deleted one. The
  iCalendar UID survives the move, but EWS offers no way to look an item up
  by it: `FindItem` drops the property (see `Exchange.Requests`), and a
  search restriction has to name the binary `GlobalObjectId` the UID is
  derived from. So a folder is read as the sync reads it, `FindItem` over the
  sync window and a batched `GetItem` (`Provider.list_calendar_items/2`), and
  its items are matched on the UID they carry. The event is found wherever,
  and whenever within the window, a sync would show it.

  The item id is still asked first, because an event that has not moved is
  found that way in one round trip. Only an answer that the id is gone leads
  to the search.

  ## Which folders

  `fetch_event/2` reads the folders the integration's item read covers
  (`Provider.item_client_configs/1`): the selected calendars, or the
  mailbox's default one when none is. `find_moved_event/2` reads every other
  calendar folder of the login's own mailbox it can write to, since the
  organiser may have moved the event into one Tymeslot does not show. A folder
  the login can only read is never asked: nothing can have been moved into
  it, and its refusal would leave the event's absence unproven.

  A cancelled copy counts as none. A folder that cannot be read leaves the
  event's absence unproven, unless another folder has it.

  ## An event cached under its item id cannot be proven gone

  An event the dashboard created is cached under its item id until a sync
  reads its UID (`Exchange.StandInQueries`). Once that id is gone, nothing
  else names the event, so the answer is `{:error, :unconfirmed}` rather than
  `:not_found`.
  """

  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.Exchange.Client
  alias Tymeslot.Integrations.Calendar.Exchange.ClientConfig
  alias Tymeslot.Integrations.Calendar.Exchange.FolderDiscovery
  alias Tymeslot.Integrations.Calendar.Exchange.ItemDiscovery
  alias Tymeslot.Integrations.Calendar.Exchange.Provider
  alias Tymeslot.Integrations.Calendar.Exchange.Requests
  alias Tymeslot.Integrations.Calendar.Exchange.Writes
  alias Tymeslot.Integrations.Calendar.Shared.EventSearch
  alias Tymeslot.Integrations.Calendar.Sync

  @type answer :: {:ok, [CalendarEvent.t()]} | {:error, :not_found} | {:error, term()}

  @doc """
  Fetches the event at the item id in `provider_event_id`, and failing that
  looks for it by its iCalendar UID in the folders the integration reads.
  """
  @spec fetch_event(ClientConfig.t() | map(), map()) :: answer()
  def fetch_event(client, event_ref) do
    config = ClientConfig.new(client)

    with {:error, :not_found} <- at_item_id(config, event_ref),
         {:ok, uid} <- search_uid(event_ref) do
      config |> Provider.item_client_configs() |> first_in(uid)
    end
  end

  @doc """
  Looks for the event by its iCalendar UID in the calendar folders of the
  login's own mailbox that the integration does not read and the login can
  write to.
  """
  @spec find_moved_event(ClientConfig.t() | map(), map()) :: answer()
  def find_moved_event(client, event_ref) do
    config = ClientConfig.new(client)

    with {:ok, uid} <- search_uid(event_ref),
         {:ok, folders} <- unread_folders(config) do
      first_in(folders, uid)
    end
  end

  defp at_item_id(config, %{provider_event_id: item_id} = event_ref)
       when is_binary(item_id) and item_id != "" do
    with {:ok, items} <-
           config |> ItemDiscovery.fetch_items([{item_id, ""}]) |> Writes.name_gone(),
         {:ok, events} <-
           Provider.normalise_events(items, context(config, event_ref[:calendar_id])) do
      live(events)
    end
  end

  defp at_item_id(_config, _event_ref), do: {:error, :not_found}

  defp first_in(folders, uid) do
    window = Sync.window()
    EventSearch.first_found(folders, &in_folder(&1, uid, window))
  end

  # The UID the item carries: the series' for an occurrence, which is cached
  # under its own item id. A row still cached under its item id names none.
  defp search_uid(event_ref) do
    item_id = Map.get(event_ref, :provider_event_id)

    case Enum.find(
           [Map.get(event_ref, :ical_uid), Map.get(event_ref, :uid)],
           &(is_binary(&1) and &1 not in ["", item_id])
         ) do
      nil -> {:error, :unconfirmed}
      uid -> {:ok, uid}
    end
  end

  defp in_folder(folder, uid, {from, to}) do
    with {:ok, items} <- Provider.list_calendar_items(folder, start_time: from, end_time: to),
         {:ok, events} <- Provider.normalise_events(items, context(folder, folder.calendar_id)) do
      events
      |> Enum.filter(&match?(%{"ical_uid" => ^uid}, &1.provider_metadata))
      |> live()
    end
  end

  defp live(events) do
    case Enum.reject(events, &(&1.status == :cancelled)) do
      [] -> {:error, :not_found}
      found -> {:ok, found}
    end
  end

  defp unread_folders(config) do
    read = config |> Provider.item_client_configs() |> Enum.map(& &1.calendar_id)

    with {:ok, doc} <- Client.call(config, Requests.find_folder()),
         {:ok, calendars} <- FolderDiscovery.parse_calendars(doc) do
      {:ok,
       for(
         %{id: id, read_only: false} <- calendars,
         id not in read,
         do: %{config | calendar_id: id}
       )}
    end
  end

  # The folder an event is cached under, as the sync names it
  # (`Exchange.ItemCache.item_context/2`).
  defp context(config, folder) do
    %{
      calendar_integration_id: config.calendar_integration_id,
      provider_calendar_id: to_string(folder || :calendar),
      synced_at: DateTime.utc_now()
    }
  end
end
