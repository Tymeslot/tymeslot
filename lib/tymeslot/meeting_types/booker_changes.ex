defmodule Tymeslot.MeetingTypes.BookerChanges do
  @moduledoc """
  Whether the booker may cancel or move a booking themselves, from the links
  in their emails and the public cancel and reschedule pages
  (`meeting_types.allow_booker_changes`, on by default).

  With it off, the host handles every change from their dashboard: the
  emails leave the links out and the public pages refuse with
  `:changes_by_host`, asking the booker to contact the host
  (`Tymeslot.Bookings.Policy.can_booker_cancel?/1` and
  `Tymeslot.Bookings.Policy.can_booker_reschedule?/1`). A host who asks for a
  new time (`Tymeslot.Bookings.RescheduleRequest`) still gets one picked.

  The setting is read from the meeting type when it is asked, never copied
  onto the booking, so turning it off covers bookings already made and the
  links in emails already sent. A meeting with no meeting type, or whose type
  is gone, keeps the default.

  It covers one-to-one bookings. A group seat and a session of a series are
  managed through their own links (`Tymeslot.Meetings.Recipient`,
  `Tymeslot.BookingSeries`), which this setting leaves as they are.
  """

  alias Tymeslot.MeetingTypes.MeetingTypeQueries

  @doc "Whether the booker of `meeting` may cancel or move it themselves."
  @spec allowed?(map()) :: boolean()
  def allowed?(%{capacity: capacity}) when is_integer(capacity) and capacity > 1, do: true
  def allowed?(%{series_id: series_id}) when is_binary(series_id), do: true

  def allowed?(%{meeting_type_id: id, organizer_user_id: user_id})
      when is_integer(id) and is_integer(user_id),
      do: MeetingTypeQueries.allow_booker_changes?(id, user_id)

  def allowed?(_meeting), do: true
end
