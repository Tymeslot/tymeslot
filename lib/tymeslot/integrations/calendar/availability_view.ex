defmodule Tymeslot.Integrations.Calendar.AvailabilityView do
  @moduledoc """
  Which of an integration's calendars the availability reads take in: the
  ones the owner lets block (`Selection.blocking?/1`).

  `of/1` is the live read's half, `rules/1` the cached reads'. Both give the
  same answer for the same integration:

    * no calendar list (it predates selection), or nothing selected (Google
      and Outlook then read the account's primary calendar): read whole, as
      before the choice existed;
    * calendars selected and none blocking: not read at all;
    * otherwise: its blocking calendars only, read-only ones included.

  An Exchange mailbox's busy time is read for the whole mailbox, cached
  under no folder's id, and stands for its main calendar: it is read
  whole unless the owner has set that calendar not to block, whether or not
  it is shown, and not at all if they have. Its other folders never block.

  An Exchange login may also list calendars of other people's mailboxes
  (entries with an `owner_address`), whose busy time is cached under the
  entry's id (`Exchange.IntervalNormaliser`). Once it lists any, its rows
  are read by calendar: the login's own, as above, and each such calendar's
  that blocks (`Selection.blocking?/1`). The live read does not narrow an
  Exchange integration, since it answers from that same cache;
  `Exchange.Provider.list_events/2` applies `rules/1` itself.
  """

  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.Exchange.IntervalNormaliser
  alias Tymeslot.Integrations.Calendar.Exchange.MainCalendarQueries
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.Selection

  @doc """
  The integration as the live availability read must see it: `calendar_list`
  narrowed to its blocking calendars, with `calendar_paths` to match, the
  integration unchanged when it is read whole, or `nil` when it is not read.

  Dropping an integration rather than passing it on with an empty list is
  load-bearing: Google and Outlook read the account's primary calendar when
  no calendar is selected.
  """
  @spec of(map()) :: map() | nil
  def of(integration) do
    case reading(integration) do
      :whole -> integration
      :none -> nil
      {:only, blocking} -> narrow(integration, blocking)
    end
  end

  @doc """
  Per integration id, the `t:Selection.visibility_rule/0` that keeps only the
  cached rows `of/1` would read: `:all` for an integration read whole,
  `:none` for one not read.
  """
  @spec rules([map()]) :: %{integer() => Selection.visibility_rule()}
  def rules(integrations) do
    Map.new(integrations, fn integration ->
      rule =
        case reading(integration) do
          :whole ->
            :all

          :none ->
            :none

          {:only, blocking} ->
            Selection.entries_rule(blocking ++ primary_alias(integration, blocking))
        end

      {integration.id, rule}
    end)
  end

  defp reading(%{calendar_list: list} = integration) do
    entries = Enum.map(list || [], &CalendarEntry.normalize/1)

    cond do
      ProviderConfig.ews?(Map.get(integration, :provider)) -> mailbox_reading(entries)
      not Enum.any?(entries, & &1.selected) -> :whole
      true -> only(Selection.blocking_calendars(entries))
    end
  end

  defp mailbox_reading(entries) do
    case Enum.split_with(entries, &(&1.owner_address not in [nil, ""])) do
      {[], own} ->
        if own_blocks?(own), do: :whole, else: :none

      {delegated, own} ->
        only(own_rows(own) ++ Selection.blocking_calendars(delegated))
    end
  end

  # A mailbox whose main calendar is not listed (connected before folders
  # were, or a server naming none the default) blocks as it always did.
  defp own_blocks?(own) do
    not match?(%CalendarEntry{blocks_availability: false}, Enum.find(own, & &1.primary))
  end

  # The login's own rows, which are filed under the placeholder the busy
  # intervals carry, the names the main calendar goes by, or a folder's id.
  defp own_rows(own) do
    if own_blocks?(own) do
      names =
        [IntervalNormaliser.mailbox_calendar_id() | MainCalendarQueries.names()]
        |> Enum.reject(&(&1 in [nil, ""]))
        |> Enum.map(&%CalendarEntry{id: &1})

      names ++ own
    else
      []
    end
  end

  # Google and Outlook rows cached before discovery named the account's
  # default calendar are filed under "primary", the name both APIs give it,
  # until a later read relabels them (`Outlook.FeedCalendar`). They are that
  # calendar's rows, so they block exactly when it does.
  @primary_alias "primary"

  defp primary_alias(integration, blocking) do
    if ProviderConfig.in_family?(Map.get(integration, :provider), :oauth) and
         Enum.any?(blocking, & &1.primary),
       do: [%CalendarEntry{id: @primary_alias}],
       else: []
  end

  defp only([]), do: :none
  defp only(blocking), do: {:only, blocking}

  # Narrowing would hand an Exchange read entries that stand for cached rows
  # rather than calendars; its cache read filters by `rules/1` instead.
  defp narrow(integration, blocking) do
    if ProviderConfig.ews?(Map.get(integration, :provider)),
      do: integration,
      else: narrow_list(integration, blocking)
  end

  defp narrow_list(integration, blocking) do
    Map.merge(integration, %{
      calendar_list: blocking,
      calendar_paths: Selection.derive_selected_paths(blocking)
    })
  end
end
