defmodule Tymeslot.Meetings.MeetingLocation do
  @moduledoc """
  Where a meeting is held, when it has both a place and a video room.
  """

  @doc """
  The place a meeting is held at, as written, for one held somewhere named:
  an in-person or custom location with its text. Such a meeting can also
  have a video room (Quick Add offers both), and the place is then still the
  location, the room being linked on its own. nil for any other meeting,
  and for a plain map that carries no `location_kind`.
  """
  @spec place(map()) :: String.t() | nil
  def place(%{location_kind: kind, location: location})
      when kind in [:in_person, :custom] and is_binary(location) and location != "",
      do: location

  def place(_meeting), do: nil

  @doc """
  The fields of a meeting whose video room is gone: no room, none of its
  links, and the place it is held at (`place/1`) as its only location, since
  the room's link stands in for the location of a meeting held nowhere else.
  """
  @spec without_room(map()) :: map()
  def without_room(meeting),
    do: %{
      video_room_id: nil,
      video_room_ical_uid: nil,
      video_room_enabled: false,
      video_room_not_found_at: nil,
      organizer_video_url: nil,
      attendee_video_url: nil,
      meeting_url: nil,
      location: place(meeting)
    }
end
