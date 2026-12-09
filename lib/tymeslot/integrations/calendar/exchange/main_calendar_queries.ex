defmodule Tymeslot.Integrations.Calendar.Exchange.MainCalendarQueries do
  @moduledoc """
  Which cached Exchange rows are in the mailbox's main calendar, the only one
  whose events the availability read answers (`AvailabilityView`).
  """

  import Ecto.Query, warn: false

  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Repo

  # How a row in the main calendar is filed when not by the folder's id
  # (`Exchange.Provider.create_event/2`, `Exchange.ItemCache.item_context/2`).
  @names [nil, "", "primary", "calendar"]

  @doc """
  The `provider_calendar_id`s a row in the main calendar is filed under when
  not under the folder's own id.
  """
  @spec names() :: [String.t() | nil]
  def names, do: @names

  @doc """
  Whether a row of the integration filed under `folder_id` is in the main
  calendar; `:unknown` when the mailbox names no folder as its main one.
  """
  @spec holds?(pos_integer(), String.t() | nil) :: boolean() | :unknown
  def holds?(_integration_id, name) when name in @names, do: true

  def holds?(integration_id, folder_id) do
    case folder_id(integration_id) do
      nil -> :unknown
      main_id -> main_id == folder_id
    end
  end

  @doc "Those of the integration's `rows` known to be in the main calendar."
  @spec filter(pos_integer(), [row]) :: [row] when row: %{provider_calendar_id: String.t() | nil}
  def filter(_integration_id, []), do: []

  def filter(integration_id, rows) do
    ids = [folder_id(integration_id) | @names]
    Enum.filter(rows, &(&1.provider_calendar_id in ids))
  end

  defp folder_id(integration_id) do
    folders =
      CalendarIntegrationSchema
      |> where([i], i.id == ^integration_id)
      |> select([i], i.calendar_list)
      |> Repo.one()

    Enum.find_value(folders || [], fn folder ->
      entry = CalendarEntry.normalize(folder)
      if entry.primary, do: entry.id
    end)
  end
end
