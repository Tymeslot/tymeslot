defmodule Tymeslot.Integrations.Video.EventRoom do
  @moduledoc """
  Tells a video room that is itself a calendar event from one the video
  provider holds on its own.

  A Teams meeting on the same Microsoft account as the event's calendar, and
  the Meet conference Google makes for an event of the same Google account,
  have the event's own id as their room id. Such a room is never the video
  provider's to update or delete: deleting it deletes the event from the
  organiser's calendar and mails its attendees a cancellation.
  """

  @doc """
  Whether the room `room_id` is the calendar event `provider_event_id`.

  A missing id never matches, so a record with neither a room nor an event
  does not count.
  """
  defguard is_event_room(room_id, provider_event_id)
           when is_binary(room_id) and room_id == provider_event_id
end
