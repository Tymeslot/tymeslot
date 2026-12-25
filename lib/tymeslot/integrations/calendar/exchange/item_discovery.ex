defmodule Tymeslot.Integrations.Calendar.Exchange.ItemDiscovery do
  @moduledoc """
  Turns a `FindItem` response into the ids a batched `GetItem` is built from.

  `FindItem` is asked over a `CalendarView` with `BaseShape=IdOnly`, so ids are
  the whole of what it answers: it cannot return an item's iCalendar `UID` —
  the property is silently dropped rather than faulted — and a cached event
  needs a stable uid, which is why the fields come from a second round trip
  through `Exchange.EventNormaliser` rather than from here.

  ## A failed response message fails the walk

  The response code is read before the items are. A `FindItem` message that
  failed carries no `m:RootFolder`, so walking straight to the ids answers `[]`
  for a folder that could not be read at all — which the sync layer cannot tell
  from a genuinely empty window and persists as an emptied calendar.
  `Soap.require_success/2` surfaces the server's own code instead.

  ## A long range is read in several views

  EWS refuses a `CalendarView` over two years long
  (`ErrorCalendarViewRangeTooBig`), and a sync reads further than that, so
  `list_item_ids/5` asks for one view after another. The first that fails fails
  the read.

  ## A view too full to be answered is split

  `FindItem` answers at most the server's `EWSFindCountLimit` worth of items,
  1,000 by default, and cuts a fuller view short or refuses it
  (`item_ids/1`). Pages are no way out: `FindItem` takes a `CalendarView` or
  an indexed page view, not both. So such a view is read as two halves, down to
  one of `@min_view_days`; if that is still too full, the read fails, since a
  part of a calendar must never pass for the whole of it.

  ## Fetching the fields lives here too

  `fetch_items/2` is the second half of the same read: the batched `GetItem`
  the ids feed. It sits beside them because both callers of the item path need
  the pair — `Exchange.Provider.list_calendar_items/2` gets its ids from
  `FindItem` over a window, and `Exchange.ItemSync` gets them from a change
  feed — and a second copy of the batch-and-guard sequence in either would be
  a second place to remember that an all-failed batch must not read as an
  empty calendar.
  """

  # Only the sigil: every xpath goes through `Soap.xpath/2,3`, which binds the
  # EWS namespace prefixes onto the spec and onto every subspec.
  import SweetXml, only: [sigil_x: 2]

  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.Exchange.Client
  alias Tymeslot.Integrations.Calendar.Exchange.EventNormaliser
  alias Tymeslot.Integrations.Calendar.Exchange.Requests
  alias Tymeslot.Integrations.Calendar.Exchange.RequestWindows
  alias Tymeslot.Integrations.Calendar.Exchange.Soap

  # `GetItem` answers with `BaseShape=Default`, which carries each item's full
  # body, so one request for a whole window (up to the server's
  # `FindCountLimit`, 1000 by default) could run to tens of megabytes. A
  # hundred ids keeps every response comfortably inside the EWS byte budget.
  @get_item_batch_size 100

  # Two years, counted without a leap day so that no such span exceeds them.
  @max_view_days 730

  @min_view_days 1

  @typedoc """
  An item id and the change key stating which version of it was seen. The
  change key is `""` where the server stated none.
  """
  @type id_pair :: {String.t(), String.t()}

  @doc """
  Lists the ids of the items of `folder` that fall between `from` and `to`,
  each once: an item reaching over the end of one view is in the next too.

  `{:error, :truncated}` when more items fall on a single day than the server
  answers at once. With `deadline:`, a time on the monotonic clock in
  milliseconds, no request is begun after it, and what is left unread is
  `{:error, :timeout}`.
  """
  @spec list_item_ids(
          Client.config(),
          :calendar | String.t(),
          DateTime.t(),
          DateTime.t(),
          keyword()
        ) :: {:ok, [id_pair()]} | {:error, term()}
  def list_item_ids(config, folder, from, to, opts \\ []) do
    read = &find_items(config, folder, &1, opts[:deadline])
    views = RequestWindows.tile(from, to, @max_view_days)

    with {:ok, ids} <- ids_in_views(views, read),
         do: {:ok, Enum.uniq_by(ids, &elem(&1, 0))}
  end

  defp ids_in_views(views, read) do
    Enum.reduce_while(views, {:ok, []}, fn view, {:ok, acc} ->
      case ids_in_view(view, read) do
        {:ok, ids} -> {:cont, {:ok, acc ++ ids}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp ids_in_view(view, read) do
    with {:error, :truncated} = too_full <- read.(view) do
      case RequestWindows.halve(view, @min_view_days) do
        {:ok, {earlier, later}} -> ids_in_views([earlier, later], read)
        :error -> too_full
      end
    end
  end

  defp find_items(config, folder, {from, to}, deadline) do
    with :ok <- in_time(deadline),
         {:ok, doc} <- Client.call(config, Requests.find_item(folder, from, to)),
         do: item_ids(doc)
  end

  defp in_time(nil), do: :ok

  defp in_time(deadline),
    do: if(Clock.monotonic_ms() < deadline, do: :ok, else: {:error, :timeout})

  @doc """
  Extracts every calendar item id a parsed `FindItem` response carries, and
  `{:error, :truncated}` when the view holds more than the server answers.

  A server says so in one of two ways: it refuses the view with
  `ErrorExceededFindCountLimit`, or answers a part of it marked with
  `IncludesLastItemInRange="false"` on `m:RootFolder`. Only that explicit
  `false` reads as cut: a server that states nothing is taken at its word.
  """
  @spec item_ids(Soap.document()) ::
          {:ok, [id_pair()]} | {:error, :truncated} | {:error, Soap.failure()}
  def item_ids(doc) do
    case Soap.require_success(doc, "FindItemResponseMessage") do
      {:ok, messages} ->
        if Enum.any?(messages, &truncated?/1),
          do: {:error, :truncated},
          else: {:ok, ids_in_messages(messages)}

      {:error, {:response_code, "ErrorExceededFindCountLimit"}} ->
        {:error, :truncated}

      failure ->
        failure
    end
  end

  @doc """
  Fetches the given items' fields with batched `GetItem` requests, at most
  #{@get_item_batch_size} ids to a request, answering the items in the order
  the ids were given.

  An empty list is answered `{:ok, []}` without a round trip: `m:ItemIds`
  demands a child, so an empty batch would be answered with a schema fault
  rather than an empty list. A batch answered over the response budget is
  split in half and retried, down to single items; any other failure, or one
  item over budget on its own, fails the whole read. No partial window is
  answered.

  Answers the raw `t:CalendarItem` elements, which
  `Exchange.EventNormaliser.normalise_events/2` turns into `CalendarEvent`
  structs. The batch-level guard is applied first, so a response in which
  every message failed is an error rather than an empty calendar, and so is
  one in which no item came back with the properties the request asked for.

  `deadline:` is as `list_item_ids/5` takes it.
  """
  @spec fetch_items(Client.config(), [id_pair()], keyword()) ::
          {:ok, [Soap.document()]} | {:error, term()}
  def fetch_items(config, ids, opts \\ [])
  def fetch_items(_config, [], _opts), do: {:ok, []}

  def fetch_items(config, ids, opts) do
    batches = Enum.chunk_every(ids, @get_item_batch_size)

    with {:ok, docs} <- fetch_batches(config, batches, opts[:deadline]),
         :ok <- EventNormaliser.require_readable_batch(docs),
         items = Enum.flat_map(docs, &EventNormaliser.parse_items/1),
         :ok <-
           EventNormaliser.require_requested_properties(
             items,
             Map.get(config, :calendar_integration_id)
           ) do
      {:ok, items}
    end
  end

  defp fetch_batches(config, batches, deadline) do
    fetched =
      Enum.reduce_while(batches, {:ok, []}, fn batch, {:ok, acc} ->
        with :ok <- in_time(deadline),
             {:ok, docs} <- fetch_batch(config, batch) do
          {:cont, {:ok, [docs | acc]}}
        else
          {:error, _reason} = error -> {:halt, error}
        end
      end)

    with {:ok, acc} <- fetched, do: {:ok, acc |> Enum.reverse() |> Enum.concat()}
  end

  # A batch whose bodies outgrow the response budget is halved until each half
  # fits, so a few very large invitations cost extra round trips rather than
  # the whole read. Only a single item that is over budget on its own still
  # fails the read.
  defp fetch_batch(config, [_first, _second | _rest] = ids) do
    case Client.call(config, Requests.get_item(ids)) do
      {:error, :response_too_large} ->
        {left, right} = Enum.split(ids, div(length(ids), 2))

        with {:ok, left_docs} <- fetch_batch(config, left),
             {:ok, right_docs} <- fetch_batch(config, right) do
          {:ok, left_docs ++ right_docs}
        end

      other ->
        wrap(other)
    end
  end

  defp fetch_batch(config, ids), do: config |> Client.call(Requests.get_item(ids)) |> wrap()

  defp wrap({:ok, doc}), do: {:ok, [doc]}
  defp wrap({:error, _reason} = error), do: error

  defp ids_in_messages(messages),
    do: messages |> Enum.flat_map(&ids_in/1) |> Enum.reject(&is_nil/1)

  defp truncated?(message),
    do: Soap.text(message, ~x"./m:RootFolder/@IncludesLastItemInRange") == "false"

  defp ids_in(message) do
    message
    |> Soap.xpath(~x"./m:RootFolder/t:Items/t:CalendarItem/t:ItemId"l)
    |> Enum.map(&to_id_pair/1)
  end

  # An id is what makes an item fetchable, so one without it is dropped rather
  # than sent. The change key is not: EWS treats it as optional, and a
  # `GetItem` naming an id alone is a valid request for the current version of
  # that item, which is what a sync wants anyway.
  defp to_id_pair(item_id) do
    case Soap.text(item_id, ~x"./@Id") do
      nil -> nil
      id -> {id, Soap.text(item_id, ~x"./@ChangeKey") || ""}
    end
  end
end
