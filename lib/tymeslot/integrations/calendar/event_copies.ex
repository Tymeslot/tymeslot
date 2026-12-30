defmodule Tymeslot.Integrations.Calendar.EventCopies do
  @moduledoc """
  Whether two events cached under one uid, one after the other, are the same
  event, or two people's copies of one meeting.

  Every copy of a meeting carries the meeting's UID, and the cache has one row
  for it. So a row can come to stand for the copy in another calendar
  (`Outlook.FeedHoldings`) while something kept or waiting for it means the copy
  it stood for before. Another id alone does not tell: an event can be given a
  new one when it moves to another calendar, or when a date of a series is
  changed on its own.
  """

  alias Tymeslot.Integrations.Calendar.Outlook.EventAddress

  @typedoc "Where an event is: the calendar it is filed under, and its id."
  @type place :: {calendar_id :: String.t() | nil, event_id :: String.t() | nil}

  @doc """
  Whether the event of `integration` cached at `before` is the one cached at
  `now` under the same uid.

  With another id it is while it is in the same calendar, which holds one copy
  of a meeting, and in Outlook while it is in the same mailbox, whose calendars
  hold one copy between them. Anywhere else nothing tells an event that was
  moved from another copy, and the answer is no, so that a caller about to
  delete the event leaves alone what may be somebody else's.
  """
  @spec same_event?(map(), place(), place()) :: boolean()
  def same_event?(_integration, {_calendar, nil}, _now), do: true
  def same_event?(_integration, _before, {_calendar, nil}), do: true
  def same_event?(_integration, {_from, id}, {_to, id}), do: true

  def same_event?(_integration, {calendar, _old_id}, {calendar, _new_id})
      when is_binary(calendar),
      do: true

  # `EventAddress.calendar/2` is nil for each of the account's own calendars.
  def same_event?(%{provider: "outlook"} = integration, {from, _old_id}, {to, _new_id}),
    do: EventAddress.calendar(integration, from) == EventAddress.calendar(integration, to)

  def same_event?(_integration, _before, _now), do: false
end
