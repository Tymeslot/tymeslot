defmodule Tymeslot.Integrations.Calendar.Exchange.EventLookup do
  @moduledoc """
  Finds one event of an Exchange mailbox on the server, for the provider's
  `fetch_event/2` and `find_moved_event/2` (see
  `Tymeslot.Integrations.Calendar.Provider`).

  ## The item id first, then the iCalendar UID

  `fetch_event/2` asks for the item at its item id, one round trip that finds
  any event that has not moved. It answers for that id alone: EWS gives an
  item a new id when it moves to another folder, so an id the server no
  longer knows cannot tell a moved event from a deleted one, and its
  `:not_found` is the runtime's cue to call `find_moved_event/2`
  (`Runtime.EventOperations.fetch_event/2`). The runtime asks once per client
  and an Exchange integration has two, both reaching the whole mailbox, which
  is why the search is not done here: it would run twice.

  `find_moved_event/2` looks the event up by its iCalendar UID, which a move
  keeps. EWS offers no way to search by it: `FindItem` drops the property
  (see `Exchange.Requests`), and a search restriction has to name the binary
  `GlobalObjectId` the UID is derived from. So each folder is read as the
  sync reads it, `FindItem` over a `CalendarView` and a batched `GetItem`,
  and its items are matched on the UID they carry.

  ## Around the event's own time first, and for a limited time

  A move keeps the event's time too, so a ref carrying the start the event
  was cached with (`start`) is looked for a day either side of it first, a
  margin that also covers an all-day event's date, taken as midnight UTC, in
  any zone. Found there, the answer stands. Not found in any folder, the
  event may also have been rescheduled since the sync, so the search runs
  again over the whole range a sync reads (`Sync.booking_window/0`), wherever
  a sync would show it: the full read is paid only when the narrow one
  misses. A ref without a start is looked for over that whole range alone.

  A view too full for the server to answer is read in parts
  (`ItemDiscovery.list_item_ids/5`). A folder with a day it cannot answer in
  full is `{:error, :truncated}`, and one still unread when `@search_ms` are
  up `{:error, :timeout}`: either leaves the event's absence unproven.

  ## Which folders, each read once

  First the calendars the integration has selected, among them a calendar of
  another person's mailbox, into which a delegate may have moved the event.
  Then, only if none of them has it, the other calendar folders of the
  login's own mailbox, listed by `FindFolder`, since the organiser may have
  moved it into one Tymeslot does not show; with nothing selected, those are
  all of them, the default calendar included. They are listed once per
  lookup, however many windows it reads them over.

  A folder the login can only read is never asked, selected or not: nothing
  can have been moved into it, and its refusal would leave the event's
  absence unproven. A folder the login can write to that refuses the read
  does leave it unproven, unless another folder has the event, and so does
  one read short. A cancelled copy counts as none.

  ## An event cached under its item id cannot be proven gone

  An event the dashboard created is cached under its item id until a sync
  reads its UID (`Exchange.StandInQueries`). Once that id is gone, nothing
  else names the event, so the answer is `{:error, :unconfirmed}` rather than
  `:not_found`.
  """

  alias Tymeslot.Clock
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

  @search_margin_days 1

  # How long a search may go on beginning requests. The write it is made for
  # has to end within `WriteDeadline`.
  @search_ms :timer.seconds(30)

  @doc """
  Fetches the event at the item id in `provider_event_id`. `:not_found` when
  the server no longer knows the id, or the ref names none.
  """
  @spec fetch_event(ClientConfig.t() | map(), map()) :: answer()
  def fetch_event(client, %{provider_event_id: item_id} = event_ref)
      when is_binary(item_id) and item_id != "" do
    config = ClientConfig.new(client)

    with {:ok, items} <-
           config |> ItemDiscovery.fetch_items([{item_id, ""}]) |> Writes.name_gone(),
         {:ok, events} <-
           Provider.normalise_events(items, context(config, event_ref[:calendar_id])) do
      live(events)
    end
  end

  def fetch_event(_client, _event_ref), do: {:error, :not_found}

  @doc """
  Looks for the event by its iCalendar UID in the calendars the integration
  has selected, then in the other calendar folders of the login's own
  mailbox, reading only folders the login can write to: around the event's
  `start` where the ref carries one, and then, if no folder has it there,
  over the whole range a sync reads.
  """
  @spec find_moved_event(ClientConfig.t() | map(), map()) :: answer()
  def find_moved_event(client, event_ref) do
    config = ClientConfig.new(client)
    deadline = Clock.monotonic_ms() + @search_ms

    with {:ok, uid} <- search_uid(event_ref) do
      selected = config |> Provider.item_client_configs() |> Enum.map(& &1.calendar_id)
      folders = %{selected: writable_folders(config, selected), others: :unlisted}

      event_ref
      |> search_windows()
      |> Enum.reduce_while({{:error, :not_found}, folders}, fn window, {_miss, folders} ->
        case search(config, selected, folders, {uid, window, deadline}) do
          {{:error, :not_found}, _folders} = miss -> {:cont, miss}
          answer -> {:halt, answer}
        end
      end)
      |> elem(0)
    end
  end

  # The answer for one window, and the folders with the other folders listed
  # once a window has needed them, so a later window does not list them again.
  defp search(config, selected, folders, sought) do
    case first_in(folders.selected, sought) do
      {:ok, _events} = found ->
        {found, folders}

      # The two answers combine as any two folders' do: a refusal in one
      # leaves the event unproven unless the other has it.
      in_selected ->
        others = listed(folders.others, config, selected)

        answer =
          EventSearch.first_found(
            [fn -> in_selected end, fn -> in_others(others, sought) end],
            & &1.()
          )

        {answer, %{folders | others: others}}
    end
  end

  defp listed(:unlisted, config, selected), do: other_folders(config, selected)
  defp listed(others, _config, _selected), do: others

  defp in_others({:ok, others}, sought), do: first_in(others, sought)
  defp in_others({:error, _reason} = error, _sought), do: error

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

  defp search_windows(%{start: %Date{} = date}),
    do: search_windows(%{start: DateTime.new!(date, ~T[00:00:00])})

  defp search_windows(%{start: %DateTime{} = start}) do
    [
      {DateTime.add(start, -@search_margin_days, :day),
       DateTime.add(start, @search_margin_days, :day)},
      Sync.booking_window()
    ]
  end

  defp search_windows(_event_ref), do: [Sync.booking_window()]

  defp first_in(folders, sought),
    do: EventSearch.first_found(folders, &in_folder(&1, sought))

  # The sync's read (`Provider.list_calendar_items/2`), within the time left.
  defp in_folder(folder, {uid, {from, to}, deadline}) do
    in_time = [deadline: deadline]

    with {:ok, ids} <-
           ItemDiscovery.list_item_ids(folder, folder.calendar_id, from, to, in_time),
         {:ok, items} <- ItemDiscovery.fetch_items(folder, ids, in_time),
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

  # The folders the item read covers (`Provider.item_client_configs/1`), less
  # those the integration lists as read-only. The default calendar it falls
  # back to with nothing selected is left to `FindFolder`, which names it by
  # its own id: read under both it would be read twice.
  defp writable_folders(config, selected) do
    read_only = for %{read_only: true, id: id} <- config.calendar_list, do: id

    for folder <- selected,
        folder != :calendar and folder not in read_only,
        do: folder_config(config, folder)
  end

  # Every folder of the login's own mailbox it can write to, but those
  # selected, which are answered for already. The default calendar first,
  # where an event moved back out of a selected calendar is likeliest to be.
  defp other_folders(config, selected) do
    with {:ok, doc} <- Client.call(config, Requests.find_folder()),
         {:ok, calendars} <- FolderDiscovery.parse_calendars(doc) do
      {:ok,
       for(
         %{id: id, read_only: false} <- Enum.sort_by(calendars, &(not &1.primary)),
         id not in selected,
         do: folder_config(config, id)
       )}
    end
  end

  defp folder_config(config, folder), do: %{config | calendar_id: folder}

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
