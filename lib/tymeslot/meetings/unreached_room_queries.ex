defmodule Tymeslot.Meetings.UnreachedRoomQueries do
  @moduledoc """
  The bookings whose video room was not found where it could still exist, and
  whose host is yet to be asked about it: those with a
  `video_room_not_found_at`.

  `Tymeslot.Meetings.VideoRoomReplacement` marks them, and one email asks the
  host about every one of theirs, after which the marks are cleared. A mark
  is also cleared when the room is found after all, or is no longer the
  booking's.
  """

  import Ecto.Query, warn: false

  alias Tymeslot.Clock
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo

  @doc """
  Marks the room `room_id` of the booking as not found, and says whether the
  booking still held it.
  """
  @spec mark(Ecto.UUID.t(), String.t()) :: boolean()
  def mark(meeting_id, room_id) do
    now = DateTime.truncate(Clock.utc_now(), :second)

    {marked, _rows} =
      MeetingSchema
      |> where([m], m.id == ^meeting_id and m.video_room_id == ^room_id)
      |> Repo.update_all(set: [video_room_not_found_at: now])

    marked > 0
  end

  @doc "The marked bookings of a host with rooms of `provider`, soonest first."
  @spec list(pos_integer(), String.t()) :: [MeetingSchema.t()]
  def list(user_id, provider) do
    MeetingSchema
    |> where([m], m.organizer_user_id == ^user_id and m.video_provider == ^provider)
    |> where([m], not is_nil(m.video_room_not_found_at) and not is_nil(m.video_room_id))
    |> order_by([m], asc: m.start_time, asc: m.id)
    |> Repo.all()
  end

  @doc "Clears the marks `meetings` were read with; one set since stays."
  @spec clear([MeetingSchema.t()]) :: :ok
  def clear(meetings) do
    meetings
    |> Enum.group_by(& &1.video_room_not_found_at, & &1.id)
    |> Enum.each(fn {marked_at, ids} ->
      MeetingSchema
      |> where([m], m.id in ^ids and m.video_room_not_found_at == ^marked_at)
      |> Repo.update_all(set: [video_room_not_found_at: nil])
    end)
  end
end
