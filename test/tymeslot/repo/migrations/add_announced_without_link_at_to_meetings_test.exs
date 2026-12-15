defmodule Tymeslot.Repo.Migrations.AddAnnouncedWithoutLinkAtToMeetingsTest do
  @moduledoc """
  The upcoming bookings announced while their video room was missing are
  marked as owed its link, and no other meeting is.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :database
  @moduletag :migrations
  @moduletag :meetings
  @moduletag sync: :migrations

  alias Tymeslot.Test.MigrationRunner

  @version 20_261_215_101_819

  setup do
    user = insert(:user)
    integration = insert(:video_integration, user: user)

    %{
      user: user,
      waiting: [
        organizer_user_id: user.id,
        video_integration_id: integration.id,
        announced_at: DateTime.utc_now(:second)
      ]
    }
  end

  test "marks upcoming meetings announced without their room", %{waiting: waiting} do
    solo = insert(:meeting, at(1, waiting))
    group = insert(:group_meeting, at(2, Keyword.put(waiting, :announced_at, nil)))

    MigrationRunner.rerun!(@version)

    assert %DateTime{} = Repo.reload!(solo).announced_without_link_at
    assert %DateTime{} = Repo.reload!(group).announced_without_link_at
  end

  test "leaves every other meeting unmarked", %{user: user, waiting: waiting} do
    series = insert(:booking_series, organizer_user: user)

    unmarked = [
      has_room: insert(:meeting, at(1, waiting ++ [video_room_id: "room"])),
      no_video: insert(:meeting, at(2, Keyword.put(waiting, :video_integration_id, nil))),
      not_announced: insert(:meeting, at(3, Keyword.put(waiting, :announced_at, nil))),
      cancelled: insert(:meeting, at(4, waiting ++ [status: :cancelled])),
      asked_to_move:
        insert(
          :meeting,
          at(5, waiting ++ [reschedule_requested_at: DateTime.utc_now(:second)])
        ),
      in_series: insert(:meeting, at(6, waiting ++ [series_id: series.id])),
      past: insert(:meeting, at(-1, waiting))
    ]

    MigrationRunner.rerun!(@version)

    assert Enum.reject(unmarked, fn {_case, meeting} ->
             is_nil(Repo.reload!(meeting).announced_without_link_at)
           end) == []
  end

  # A host's meetings may not share a start, so each is on a day of its own.
  defp at(days, attrs) do
    start_time = DateTime.add(DateTime.utc_now(:second), days, :day)
    [start_time: start_time, end_time: DateTime.add(start_time, 1, :hour)] ++ attrs
  end
end
