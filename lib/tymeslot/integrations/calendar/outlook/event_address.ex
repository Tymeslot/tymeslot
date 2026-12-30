defmodule Tymeslot.Integrations.Calendar.Outlook.EventAddress do
  @moduledoc """
  The calendar an Outlook event is addressed through.

  The account's own mailbox reaches every event in its own calendars by id
  alone (`/me/events/{id}`), whichever calendar holds it. An event in a
  calendar another person shares with or delegates to the account is not in
  that mailbox: Graph resolves it only through the calendar,
  `/me/calendars/{calendar}/events/{id}`.

  An own calendar is still addressed by id alone, since the calendar a row
  is filed under need not be the one that holds its event: rows cached
  before discovery named the default calendar read `"primary"`, and an
  event moved between the account's calendars keeps its row's label until a
  sync files it again.

  A booking whose create has not been answered goes by a UID of its own,
  which is no address at all (`own_uid?/1`).
  """

  alias Ecto.UUID

  alias Tymeslot.Integrations.Calendar.CalendarEntry

  # The names a calendar has when it is the account's default one.
  @own_default [nil, "", "primary", "default"]

  @doc """
  The calendar to address an event filed under `calendar_id` through: that
  calendar when another person shares it with the account, else nil, for
  the account's own mailbox.
  """
  @spec calendar(map(), String.t() | nil) :: String.t() | nil
  def calendar(_integration, nil), do: nil

  def calendar(integration, calendar_id) do
    shared? =
      Enum.any?(
        Map.get(integration, :calendar_list) || [],
        &(CalendarEntry.normalize(&1).id == calendar_id and not CalendarEntry.own?(&1))
      )

    if shared?, do: calendar_id
  end

  @doc """
  Whether `calendar_id` is known to be one of the account's own calendars. False
  for another person's, and for one the account does not list, or no longer: a
  calendar somebody stopped sharing goes from the list, its rows after it.
  """
  @spec own_calendar?(map(), String.t() | nil) :: boolean()
  def own_calendar?(_integration, calendar_id) when calendar_id in @own_default, do: true

  def own_calendar?(integration, calendar_id) do
    Enum.any?(
      Map.get(integration, :calendar_list) || [],
      &(CalendarEntry.normalize(&1).id == calendar_id and CalendarEntry.own?(&1))
    )
  end

  @doc """
  Whether `event_id` is a UID Tymeslot gave a booking and not an id of Graph's:
  no event is at it, and Graph need not be asked. What Graph answers to an id
  it did not mint is not documented, and a refusal would be taken for one of
  the write itself.
  """
  @spec own_uid?(String.t()) :: boolean()
  def own_uid?(event_id),
    # As text only: `UUID.cast/1` also takes any 16 bytes for a raw UUID.
    do: byte_size(event_id) == 36 and match?({:ok, _uid}, UUID.cast(event_id))
end
