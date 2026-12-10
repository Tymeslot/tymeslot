defmodule Tymeslot.Integrations.Calendar.Exchange.MainCalendarQueries do
  @moduledoc """
  Which cached Exchange rows are in a mailbox's main calendar, the only
  calendar of a mailbox whose events the availability read answers
  (`AvailabilityView`): the login's own, and the calendar of each other
  person's mailbox the login lists (an entry with an `owner_address`), which
  stands for that mailbox (`Exchange.DelegatedAvailability`).
  """

  import Ecto.Query, warn: false

  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Exchange.IntervalNormaliser
  alias Tymeslot.Repo

  # How a row in the login's main calendar is filed when not by the folder's
  # id (`Exchange.Provider.create_event/2`, `Exchange.ItemCache.item_context/2`).
  @names [nil, "", "primary", "calendar"]

  @doc """
  The `provider_calendar_id`s a row in the login's main calendar is filed
  under when not under the folder's own id.
  """
  @spec names() :: [String.t() | nil]
  def names, do: @names

  @doc """
  Whether a row of the integration filed under `folder_id` is in a mailbox's
  main calendar; `:unknown` when it is in none of another person's and the
  login's mailbox names no folder as its main one.
  """
  @spec holds?(pos_integer(), String.t() | nil) :: boolean() | :unknown
  def holds?(_integration_id, name) when name in @names, do: true

  def holds?(integration_id, folder_id) do
    {own_id, delegated_ids} = main_folders(integration_id)

    cond do
      folder_id in delegated_ids -> true
      is_nil(own_id) -> :unknown
      true -> own_id == folder_id
    end
  end

  @doc """
  Per `provider_calendar_id` a row in a mailbox's main calendar is filed
  under, the one that mailbox's busy intervals are filed under
  (`Exchange.IntervalNormaliser`): the placeholder for the login's own, and
  the calendar's own id for another person's.
  """
  @spec interval_calendars(pos_integer()) :: %{(String.t() | nil) => String.t()}
  def interval_calendars(integration_id) do
    {own_id, delegated_ids} = main_folders(integration_id)
    own = IntervalNormaliser.mailbox_calendar_id()

    own_ids = if own_id, do: [own_id | @names], else: @names

    Map.merge(
      Map.new(own_ids, &{&1, own}),
      Map.new(delegated_ids, &{&1, &1})
    )
  end

  # The id of the login's main calendar folder, `nil` when none is named, and
  # those of the other people's calendars the login lists.
  defp main_folders(integration_id) do
    entries =
      CalendarIntegrationSchema
      |> where([i], i.id == ^integration_id)
      |> select([i], i.calendar_list)
      |> Repo.one()
      |> Kernel.||([])
      |> Enum.map(&CalendarEntry.normalize/1)

    {own, delegated} = Enum.split_with(entries, &CalendarEntry.own?/1)
    own_id = Enum.find_value(own, &if(&1.primary, do: &1.id))

    {own_id, Enum.map(delegated, & &1.id)}
  end
end
