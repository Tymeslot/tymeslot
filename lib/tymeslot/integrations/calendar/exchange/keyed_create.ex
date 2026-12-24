defmodule Tymeslot.Integrations.Calendar.Exchange.KeyedCreate do
  @moduledoc """
  Creates a calendar item once, however often the create is retried.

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

  ## A server that cannot search

  Searching by an extended property is documented for Exchange, and read in
  grommunio's source from 2.48 on. A server that refuses the search, or answers
  it with something unreadable, has the item created as if none had been found,
  and so has one that ignores the restriction: only an item carrying the key
  counts as found.

  A search that got no answer at all, was throttled or had its login refused is
  different. It says nothing about an earlier item, and the create would go to
  the same server, so its error is returned for the job to retry.
  """

  import SweetXml, only: [sigil_x: 2]

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.Exchange.Client
  alias Tymeslot.Integrations.Calendar.Exchange.Requests
  alias Tymeslot.Integrations.Calendar.Exchange.Soap
  alias Tymeslot.Integrations.Calendar.Exchange.Writes

  require Logger

  @unanswered [:timeout, :network_error, :circuit_open, :rate_limited, :unauthorized]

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

      {:error, reason} when reason in @unanswered ->
        {:error, reason}

      {:error, {:rate_limited, _seconds}} = error ->
        error

      {:error, reason} ->
        Logger.warning("Exchange could not search for an earlier create, creating the item",
          calendar_integration_id: Map.get(config, :calendar_integration_id),
          reason: LogFormat.reason(reason)
        )

        Writes.create_item(config, spec, folder)
    end
  end

  def create_item(config, spec, folder), do: Writes.create_item(config, spec, folder)

  defp take_over(config, item_id, spec, folder) do
    case Writes.update_item(config, item_id, spec) do
      :ok -> {:ok, item_id}
      # Deleted since the search.
      {:error, :not_found} -> Writes.create_item(config, spec, folder)
      {:error, _reason} = error -> error
    end
  end

  defp find(config, key, folder) do
    with {:ok, doc} <- Client.call(config, Requests.find_created_item(folder, key)),
         {:ok, messages} <- Soap.require_success(doc, "FindItemResponseMessage") do
      {:ok, Enum.find_value(messages, &keyed_item_id(&1, key))}
    end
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
