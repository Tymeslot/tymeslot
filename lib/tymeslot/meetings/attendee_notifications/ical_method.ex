defmodule Tymeslot.Meetings.AttendeeNotifications.IcalMethod do
  @moduledoc """
  Single source of truth for the iCalendar METHOD and SEQUENCE used for each
  attendee-notification action. See the design spec for the full table.

  `current_sequence` is the highest SEQUENCE any guest was last sent for the
  entry. Every action after the first invitation goes out above it, a change
  of who attends included: RFC 5546 has each CANCEL raise the SEQUENCE
  (section 2.1.4) and a client keep the message with the highest one (section
  2.1.5), so a guest removed and invited again must be sent a higher number
  each time to end on the message that holds.
  """

  @type action ::
          :event_created
          | :event_updated
          | :attendees_added
          | :attendees_removed
          | :event_deleted
  @type method :: :request | :cancel

  @spec for(action, current_sequence: non_neg_integer) :: {method, non_neg_integer}
  def for(:event_created, current_sequence: _n), do: {:request, 0}
  def for(:event_updated, current_sequence: n), do: {:request, n + 1}
  def for(:attendees_added, current_sequence: n), do: {:request, n + 1}
  def for(:attendees_removed, current_sequence: n), do: {:cancel, n + 1}
  def for(:event_deleted, current_sequence: n), do: {:cancel, n + 1}

  @doc """
  The further `entries` an email changes, each with the `:sequence` it goes out
  at: the one `action` gives after the entry's own `:sent_sequence`, and never
  below `sequence`, the email's. A guest may hold one at a higher revision than
  the event's, an occurrence emailed about on its own, and a client ignores a
  VEVENT below the SEQUENCE it holds for that UID.
  """
  @spec sequenced([entry], action, non_neg_integer) :: [entry] when entry: map()
  def sequenced(entries, action, sequence) do
    Enum.map(entries, fn entry ->
      {_method, own} = __MODULE__.for(action, current_sequence: entry[:sent_sequence] || 0)
      Map.put(entry, :sequence, max(own, sequence))
    end)
  end
end
