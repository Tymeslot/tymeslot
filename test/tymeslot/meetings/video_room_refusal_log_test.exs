defmodule Tymeslot.Meetings.VideoRoomRefusalLogTest do
  @moduledoc """
  A video integration switched off or waiting to be reconnected is the
  owner's to fix, and the meeting goes ahead without a room, so adding the
  room is refused without logging a failure.

  The absence assertion captures with `scope: :test`, so an error line from
  a test running alongside is not mistaken for this module's own.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :meetings
  @moduletag :video

  alias Tymeslot.Meetings
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.TestMocks

  describe "add_video_room_to_meeting/1" do
    # Both refusals are the owner's to fix and the meeting goes ahead without
    # a room, so neither is logged as a failure.
    for {label, attrs, reason} <- [
          {"switched off", [is_active: false], :video_integration_inactive},
          {"waiting to be reconnected", [needs_reauth: true], :video_integration_needs_reauth}
        ] do
      test "does not log a video integration #{label} as a failure" do
        user = insert(:user)
        _profile = insert(:profile, user: user)

        video_integration =
          insert(:video_integration, [user: user, provider: "mirotalk"] ++ unquote(attrs))

        meeting =
          insert(:meeting,
            organizer_user_id: user.id,
            organizer_email: user.email,
            video_integration_id: video_integration.id
          )

        TestMocks.setup_all_mocks()

        LogCapture.attach(scope: :test, level: :error)

        assert {:error, unquote(reason)} = Meetings.add_video_room_to_meeting(meeting.id)

        assert LogCapture.drain() == []
      end
    end
  end
end
