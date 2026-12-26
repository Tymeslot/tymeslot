defmodule Tymeslot.Integrations.Calendar.Exchange.KeyedCreate do
  @moduledoc """
  Creates a calendar item once, however often the create is retried, and
  deletes the one a create left without its id becoming known.

  An answer lost after the server wrote the item (a timeout) leaves an item
  nothing addresses, and EWS has no way to replay a create. So an item whose
  spec carries a `:creation_key` (a digest of the key
  `Tymeslot.Meetings.CalendarEventMapping.with_creation_key/2` makes) holds it
  as an extended property, and the target folder is searched for that property
  before each such create. An item found there is the one an earlier attempt
  wrote: it is brought up to date, since the booking may have moved meanwhile,
  and answered as the created one.

  The search precedes a job's first attempt too. The job's attempt number does
  not tell whether an earlier create was sent: another job may have sent it,
  and a snooze leaves the number as it was. An item without a key is created
  straight away.

  ## Deleting

  A booking cancelled after such an answer was lost has no item id to delete by.
  EWS refuses the booking's own UID as it refuses the id of an item that is gone,
  so that refusal alone does not say the calendar is clear. The item is looked
  for by its key before the delete counts it as gone.

  ## A server that cannot search

  Searching by an extended property is documented for Exchange, and read in
  grommunio's source from 2.48 on. A server that refuses the search, or answers
  it with something unreadable, has the item created as if none had been found,
  and so has one that ignores the restriction: only an item carrying the key
  counts as found. A delete then has only the item id to go by.

  Any other failure is not an answer: a timeout, a login refused, a server that
  is throttling, down or without its mailbox store. It says nothing about an
  earlier item, and the write would go to the same server, so its error is
  returned for the job to retry. A bare 500 counts as one, since a server
  refusing a request it does not support says so in a SOAP fault. Should one
  answer every search with a bare 500, its bookings are not written and the
  host is told, rather than an outage passing for a refusal and leaving a second
  item nobody hears of.
  """

  import SweetXml, only: [sigil_x: 2]

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.Exchange.Client
  alias Tymeslot.Integrations.Calendar.Exchange.Requests
  alias Tymeslot.Integrations.Calendar.Exchange.Soap
  alias Tymeslot.Integrations.Calendar.Exchange.Writes

  require Logger

  @doc """
  `Writes.create_item/3`, answering the id of the item an earlier create under
  the same `:creation_key` wrote to `folder`, if there is one.
  """
  @spec create_item(Client.config(), Writes.spec(), :calendar | String.t()) ::
          {:ok, Writes.item_id()} | {:error, term()}
  def create_item(config, %{creation_key: key} = spec, folder) when is_binary(key) do
    case find(config, key, folder) do
      {:ok, nil} ->
        Writes.create_item(config, spec, folder)

      {:ok, item_id} ->
        take_over(config, item_id, spec, folder)

      {:error, _reason} = error ->
        error
    end
  end

  def create_item(config, spec, folder), do: Writes.create_item(config, spec, folder)

  @doc """
  `Writes.delete_item/2`, and where no item is at `item_id`, the same for the
  item in `folder` marked with `key`. `{:error, :not_found}` when there is
  neither, or no `key` to look for.
  """
  @spec delete_item(
          Client.config(),
          Writes.item_id(),
          String.t() | nil,
          :calendar | String.t()
        ) :: :ok | {:error, term()}
  def delete_item(config, item_id, key, folder) do
    case Writes.delete_item(config, item_id) do
      {:error, :not_found} when is_binary(key) -> delete_marked(config, key, folder)
      result -> result
    end
  end

  defp delete_marked(config, key, folder) do
    case find(config, key, folder) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, item_id} -> Writes.delete_item(config, item_id)
      {:error, _reason} = error -> error
    end
  end

  defp take_over(config, item_id, spec, folder) do
    case Writes.update_item(config, item_id, spec) do
      :ok -> {:ok, item_id}
      # Deleted since the search.
      {:error, :not_found} -> Writes.create_item(config, spec, folder)
      {:error, _reason} = error -> error
    end
  end

  # `{:ok, nil}` from a server that cannot search, too: it has no better answer.
  defp find(config, key, folder) do
    with {:ok, doc} <- Client.call(config, Requests.find_created_item(folder, key)),
         {:ok, messages} <- Soap.require_success(doc, "FindItemResponseMessage") do
      {:ok, Enum.find_value(messages, &keyed_item_id(&1, key))}
    else
      {:error, reason} = error ->
        if cannot_search?(reason), do: none_found(config, reason), else: error
    end
  end

  # The server took the request and declined it, or answered something that is
  # no answer to it.
  defp cannot_search?({kind, _detail}) when kind in [:soap_fault, :response_code], do: true
  defp cannot_search?({:unexpected_status, _status}), do: true

  defp cannot_search?(reason),
    do: reason in [:malformed_xml, :no_response_messages, :response_too_large]

  defp none_found(config, reason) do
    Logger.warning("Exchange cannot search for the item of an earlier create",
      calendar_integration_id: Map.get(config, :calendar_integration_id),
      reason: LogFormat.reason(reason)
    )

    {:ok, nil}
  end

  defp keyed_item_id(message, key) do
    message
    |> Soap.xpath(~x"./m:RootFolder/t:Items/t:CalendarItem"l)
    |> Enum.find_value(fn item ->
      if Soap.text(item, ~x"./t:ExtendedProperty/t:Value/text()") == key,
        do: Soap.text(item, ~x"./t:ItemId/@Id")
    end)
  end
end
