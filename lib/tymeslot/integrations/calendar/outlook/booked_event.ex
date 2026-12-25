defmodule Tymeslot.Integrations.Calendar.Outlook.BookedEvent do
  @moduledoc """
  Finds the Outlook event of a booking that Graph no longer knows by the id
  the booking has.

  Graph gives an event a new id when it moves to another calendar, so the old
  id is gone exactly as for a deleted event. The event is looked for by its
  iCalendar UID, which a move keeps (`Outlook.EventLookup`). What a booking
  asks of the answer beyond that is settled here: that the event is the host's
  own rather than a guest's copy of it, and that the calendar it was booked
  into is still one the account reaches, without which its absence proves
  nothing.
  """

  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Integrations.Calendar.Outlook.EventLookup
  alias Tymeslot.Integrations.Calendar.ProviderCalendarLabelQueries

  @typedoc """
  The event of a booking: its id, its iCalendar UID where known, and the
  calendar it was booked into.
  """
  @type ref :: %{
          provider_event_id: String.t(),
          ical_uid: String.t() | nil,
          calendar_id: String.t() | nil
        }

  # The names a booking calendar has when it is the account's default one.
  @own_default [nil, "", "primary", "default"]

  @doc """
  The raw Graph event `ref` names, and where it is.

    * `{:error, :not_found}`: its id is gone, every calendar the account can
      write to answered that it has no event with the UID, and the one booked
      into is still among those the account reaches;
    * `{:error, :guest_copy}`: only a guest's copy of it was found, which is
      not the booking's;
    * `{:error, :unconfirmed}`: its id is gone, and it cannot be said whether
      the event is. Without a UID there is nothing to search by, and that is
      final;
    * any other error: the lookup failed, which says nothing about the event.

  Calls Graph, so never to be called inside a transaction.
  """
  @spec locate(CalendarIntegrationSchema.t(), ref()) ::
          {:ok, {map(), EventLookup.place()}} | {:error, term()} | {:error, term(), term()}
  def locate(integration, %{calendar_id: booked_in} = ref) do
    answer =
      CalendarCircuitBreaker.with_breaker(:outlook, [quiet: true], fn ->
        with {:error, :not_found} <- EventLookup.locate(integration, ref),
             do: confirm_absence(integration, booked_in)
      end)

    refuse_guest_copy(answer, integration)
  end

  @doc """
  The error a write returns when the search for its event failed with
  `failure`. A calendar that refused the search has refused neither the event
  nor the connection, so its refusal does not go by the names for which a
  write is given up on or the owner asked to reconnect. Nor does a 404 for a
  list the search reads, which is no answer about the event, go by the name for
  which the event counts as gone.
  """
  @spec search_error({:error, term()} | {:error, term(), term()}) :: {:error, term()}
  def search_error({:error, reason, _message}), do: search_error({:error, reason})

  def search_error({:error, refused})
      when refused in [:unauthorized, :forbidden, :refused, :not_found],
      do: {:error, :event_search_refused}

  def search_error({:error, _reason} = error), do: error

  @doc """
  The iCalendar UIDs of the events `event_ids`, by id, as far as the last
  sync knows them: from an event's own row, or a feed's note of a copy it
  yielded. Never from the row of one of its occurrences, whose UID is another,
  and an event cached without a UID is cached under its id.
  """
  @spec ical_uids(CalendarIntegrationSchema.t(), [String.t()]) :: %{String.t() => String.t()}
  def ical_uids(_integration, []), do: %{}

  def ical_uids(integration, event_ids) do
    yielded =
      for {_calendar, %{"yielded" => %{} = copies}} <- integration.graph_calendar_feeds || %{},
          {uid, event_id} <- copies,
          do: {event_id, uid}

    cached =
      for {uid, _calendar, event_id} <-
            ProviderCalendarLabelQueries.filed_matching(integration.id, event_ids, []),
          do: {event_id, uid}

    for {event_id, uid} <- yielded ++ cached,
        event_id in event_ids and is_binary(uid) and uid != event_id,
        into: %{},
        do: {event_id, uid}
  end

  @doc """
  What it says of an event booked into the calendar `booked_in` that no
  calendar of the account was found to hold: `{:error, :not_found}` when it is
  gone, `{:error, :unconfirmed}` when that is not proven, or the error the list
  of calendars failed with.

  An account that lists no calendar it can write to was not searched. One that
  lost its access to the calendar booked into, another person's or one unknown,
  answers 404 for an event that may well stand there.
  """
  @spec confirm_absence(CalendarIntegrationSchema.t(), String.t() | nil) :: {:error, term()}
  def confirm_absence(integration, booked_in) do
    case Config.outlook_calendar_api_module().list_calendars(integration) do
      {:ok, calendars} ->
        if Enum.any?(calendars, &(&1["canEdit"] != false)) and
             (own_calendar?(integration, booked_in) or
                Enum.any?(calendars, &(&1["id"] == booked_in))),
           do: {:error, :not_found},
           else: {:error, :unconfirmed}

      {:error, type, _message} ->
        {:error, if(type == :not_found, do: :unconfirmed, else: type)}

      {:error, _reason} = error ->
        error
    end
  end

  # The account's own mailbox answers for all its calendars by event id alone.
  defp own_calendar?(_integration, calendar_id) when calendar_id in @own_default, do: true

  defp own_calendar?(integration, calendar_id) do
    Enum.any?(
      integration.calendar_list || [],
      &(CalendarEntry.normalize(&1).id == calendar_id and CalendarEntry.own?(&1))
    )
  end

  defp refuse_guest_copy({:ok, {raw, {:moved, calendar_id}}} = found, integration) do
    if guest_copy?(integration, raw, calendar_id), do: {:error, :guest_copy}, else: found
  end

  defp refuse_guest_copy(answer, _integration), do: answer

  @doc """
  Whether the raw Graph event, found in `calendar_id`, is a guest's copy.

  Whoever is invited to a meeting has a copy of it with its UID, which the
  search reaches in a calendar they share with the host. Graph calls the
  event organised by the calendar's owner or not, so one moved into another
  person's calendar is not theirs either; the owner of a copy is invited.
  """
  @spec guest_copy?(CalendarIntegrationSchema.t(), map(), String.t()) :: boolean()
  def guest_copy?(integration, %{"isOrganizer" => false} = raw, calendar_id) do
    case calendar_owner(integration, calendar_id) do
      nil ->
        true

      owner ->
        Enum.any?(raw["attendees"] || [], fn attendee ->
          address = get_in(attendee, ["emailAddress", "address"])
          is_binary(address) and String.downcase(address) == String.downcase(owner)
        end)
    end
  end

  def guest_copy?(_integration, _raw, _calendar_id), do: false

  defp calendar_owner(integration, calendar_id) do
    entry =
      (integration.calendar_list || [])
      |> Enum.map(&CalendarEntry.normalize/1)
      |> Enum.find(&(&1.id == calendar_id))

    cond do
      is_nil(entry) -> nil
      CalendarEntry.own?(entry) -> integration.provider_account_email
      true -> entry.owner_address
    end
  end
end
