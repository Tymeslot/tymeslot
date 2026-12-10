defmodule Tymeslot.Integrations.Calendar.Exchange.DelegatedMailboxUpdate do
  @moduledoc """
  Changes which other people's mailboxes a connected Exchange integration
  lists.

  The new list is checked by the integration changeset and then discovered
  before anything is written. A mailbox the login cannot open fails that
  discovery as a whole, naming the address, and the stored list and calendars
  stay as they were. Only a discovery that succeeds is stored: the list,
  together with the calendars it found merged into the owner's choices by
  `Selection.persist_discovered/2`, so the calendar of a newly listed mailbox
  arrives switched off.

  The calendars of a mailbox taken off the list are dropped before that merge.
  The merge would otherwise read them as calendars the server stopped listing,
  record them for the dashboard notice and email the owner about a removal
  they made themselves. Their cached rows go in the same transaction, so the
  removed person's busy time stops blocking at once.

  The login usually keeps its rights to a mailbox taken off the list, so a
  booking aimed at one of its calendars would still land there. A removal is
  therefore refused while a meeting type books into one of them, naming the
  meeting types, and the owner's default booking calendar is cleared when it
  was one, so bookings fall back to the login's own calendar.
  """

  alias Ecto.Changeset
  alias Tymeslot.Availability
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CalendarSelectionQueries
  alias Tymeslot.Integrations.Calendar.Discovery
  alias Tymeslot.Integrations.Calendar.IntegrationCacheQueries
  alias Tymeslot.Integrations.Calendar.Management
  alias Tymeslot.Integrations.Calendar.Selection
  alias Tymeslot.MeetingTypes.BookingCalendar
  alias Tymeslot.Repo

  @doc """
  Replaces `integration`'s list of other people's mailboxes with `addresses`
  and its calendars with those the new list discovers.

  `{:error, :not_exchange}` for an integration of any other provider,
  `{:error, changeset}` for a list the changeset refuses,
  `{:error, {:meeting_types_book_into_removed_mailbox, names}}` for a
  removal the meeting types `names` still book into, and the discovery's own
  error, a message ready to show, for a list the server refuses.
  """
  @spec update(CalendarIntegrationSchema.t(), [String.t()]) ::
          {:ok, CalendarIntegrationSchema.t()}
          | {:error,
             :not_exchange
             | Changeset.t()
             | {:meeting_types_book_into_removed_mailbox, [String.t()]}
             | term()}
  def update(%CalendarIntegrationSchema{provider: "exchange"} = integration, addresses)
      when is_list(addresses) do
    with {:ok, candidate} <- with_mailboxes(integration, addresses),
         {:ok, calendars} <- Discovery.discover_calendars_for_integration(candidate) do
      persist(integration, candidate.delegated_mailboxes, calendars)
    end
  end

  def update(%CalendarIntegrationSchema{}, _addresses), do: {:error, :not_exchange}

  # The integration as it would be with the new list, unsaved: discovery reads
  # the list from the integration it is given.
  defp with_mailboxes(integration, addresses) do
    integration
    |> CalendarIntegrationSchema.changeset(%{delegated_mailboxes: addresses})
    |> Changeset.apply_action(:update)
  end

  defp persist(integration, mailboxes, calendars) do
    result =
      Repo.transaction(fn ->
        # Ahead of the integration's row: the order every cache write takes.
        IntegrationCacheQueries.lock_cache_class(integration.id)

        with {:ok, _listed} <- store_mailboxes(integration.id, mailboxes),
             {:ok, {updated, _merged}} <- Selection.persist_discovered(integration, calendars) do
          updated
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    # A calendar dropped with its mailbox may have blocked times; inside the
    # transaction `persist_discovered/2` leaves the cache to its caller.
    with {:ok, _updated} <- result, do: Availability.changed(integration.user_id)

    result
  end

  defp store_mailboxes(id, mailboxes) do
    CalendarSelectionQueries.with_locked(id, fn fresh ->
      {listed, dropped} = Enum.split_with(fresh.calendar_list, &listed?(&1, mailboxes))
      dropped_ids = Enum.map(dropped, &CalendarEntry.normalize(&1).id)

      case BookingCalendar.meeting_types_booking_into(fresh.user_id, fresh.id, dropped_ids) do
        [] ->
          with {:ok, updated} <-
                 Management.update_calendar_integration(
                   fresh,
                   Map.merge(Selection.calendar_list_attrs(listed), %{
                     delegated_mailboxes: mailboxes,
                     default_booking_calendar_id: kept_default(fresh, dropped_ids)
                   })
                 ),
               {:ok, _dropped} <- drop_cached(fresh.id, dropped_ids),
               do: {:ok, updated}

        names ->
          {:error, {:meeting_types_book_into_removed_mailbox, names}}
      end
    end)
  end

  # The rows cached for a removed mailbox's calendars: its busy time, its
  # items and the events written into it ahead of a sync. Left in place they
  # would block until the next sync, and with no other person's mailbox
  # listed the availability read takes the integration's rows whole.
  defp drop_cached(_id, []), do: {:ok, 0}

  defp drop_cached(id, calendar_ids),
    do: IntegrationCacheQueries.replace_cached_rows(id, {:calendars, calendar_ids}, [])

  defp kept_default(%{default_booking_calendar_id: id}, dropped_ids),
    do: if(id in dropped_ids, do: nil, else: id)

  defp listed?(calendar, mailboxes) do
    case CalendarEntry.normalize(calendar) do
      %CalendarEntry{owner_address: nil} -> true
      %CalendarEntry{owner_address: address} -> String.downcase(address) in mailboxes
    end
  end
end
