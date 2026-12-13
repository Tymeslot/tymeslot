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
  """

  alias Tymeslot.Integrations.Calendar.CalendarEntry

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
end
