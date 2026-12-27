defmodule Tymeslot.Meetings.VideoRoomReleaseTest do
  @moduledoc """
  Letting go of a provider room a meeting is about to stop holding: a room
  of its own is deleted by a `"release"` job carrying the room's identity,
  and a room that is the booking's own calendar event goes to calendar sync.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :meetings
  @moduletag :video

  import Tymeslot.MeetingTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.VideoRoomRelease
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.VideoSyncWorker

  describe "release/1 for a room of its own" do
    test "copies the room's identity into the job, keyed by room" do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{video_provider: "zoom", video_room_id: "first-room"})

      assert {:ok, :scheduled} = VideoRoomRelease.release(meeting)
      assert {:ok, :already_scheduled} = VideoRoomRelease.release(meeting)

      # A second room released from the same meeting is its own job.
      assert {:ok, :scheduled} =
               VideoRoomRelease.release(%{meeting | video_room_id: "second-room"})

      assert_enqueued(
        worker: VideoSyncWorker,
        args: %{
          "action" => "release",
          "meeting_id" => meeting.id,
          "room_id" => "first-room",
          "video_provider" => "zoom",
          "organizer_user_id" => user.id
        }
      )
    end
  end

  describe "release/1 for a Teams meeting on the booking's own calendar event" do
    # Deleting the room would delete the booking's event, and Graph will not
    # take the online meeting off it, so calendar sync replaces the event.
    test "hands the booking's event to calendar sync to replace, not to the provider" do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          video_provider: "teams",
          video_room_id: "AAMk-booking-event",
          provider_event_id: "AAMk-booking-event",
          provider_event_ical_uid: "uid-of-the-event"
        })

      assert VideoRoomRelease.release(meeting) == {:ok, :calendar_event}
      refute_enqueued(worker: VideoSyncWorker)

      assert_enqueued(
        worker: CalendarEventWorker,
        args: %{
          "action" => "replace",
          "meeting_id" => meeting.id,
          "event_id" => "AAMk-booking-event",
          "event_ical_uid" => "uid-of-the-event"
        }
      )
    end

    test "still releases a Teams room that is an event of its own" do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          video_provider: "teams",
          video_room_id: "AAMk-own-event",
          provider_event_id: "AAMk-booking-event"
        })

      assert {:ok, :scheduled} = VideoRoomRelease.release(meeting)

      assert_enqueued(
        worker: VideoSyncWorker,
        args: %{"action" => "release", "room_id" => "AAMk-own-event"}
      )
    end
  end

  describe "detach/1" do
    setup do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          video_provider: "teams",
          video_room_id: "AAMk-booking-event",
          provider_event_id: "AAMk-booking-event",
          meeting_url: "https://teams.example/join",
          location: "https://teams.example/join"
        })

      %{meeting: meeting}
    end

    test "clears the room off the meeting and has calendar sync replace its event",
         %{meeting: meeting} do
      assert VideoRoomRelease.detach(meeting) == :ok

      assert {:ok, %{video_room_id: nil, meeting_url: nil, location: nil}} =
               MeetingQueries.get_meeting(meeting.id)

      assert_enqueued(
        worker: CalendarEventWorker,
        args: %{"action" => "replace", "meeting_id" => meeting.id}
      )
    end

    test "leaves a booking alone that has moved elsewhere since it was read", %{meeting: meeting} do
      moved_to_phone(meeting)

      assert VideoRoomRelease.detach(meeting) == :ok

      assert %{location: "+44 20 7946 0000", location_kind: :phone} = Repo.reload!(meeting)
      refute_enqueued(worker: CalendarEventWorker)
    end

    test "keeps the room on the meeting when the release cannot be scheduled",
         %{meeting: meeting} do
      JobRefusal.refuse_inserts(JobRefusal.worker(CalendarEventWorker), :queue_unavailable)

      assert {:error, _reason} = VideoRoomRelease.detach(meeting)

      assert {:ok, %{video_room_id: "AAMk-booking-event"}} =
               MeetingQueries.get_meeting(meeting.id)
    end
  end

  # A room its provider no longer has, as the disconnect of its integration and
  # the clean-up scans let go of it, from a page of meetings read earlier.
  describe "forget_video_room/1" do
    setup do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          video_provider: "zoom",
          video_room_id: "777",
          video_room_enabled: true,
          meeting_url: "https://zoom.us/j/777",
          location: "https://zoom.us/j/777"
        })

      %{meeting: meeting}
    end

    test "clears the room and has the booking's event refreshed", %{meeting: meeting} do
      assert Meetings.forget_video_room(meeting) == :ok

      assert %{video_room_id: nil, meeting_url: nil, location: nil} = Repo.reload!(meeting)

      assert_enqueued(
        worker: CalendarEventWorker,
        args: %{"action" => "update", "meeting_id" => meeting.id}
      )
    end

    test "leaves a booking alone that has moved elsewhere since it was read", %{meeting: meeting} do
      moved_to_phone(meeting)

      assert Meetings.forget_video_room(meeting) == :ok
      assert %{location: "+44 20 7946 0000", location_kind: :phone} = Repo.reload!(meeting)
    end

    test "leaves the room alone a booking was given since it was read", %{meeting: meeting} do
      url = "https://zoom.us/j/888"

      meeting
      |> Changeset.change(video_room_id: "888", meeting_url: url, location: url)
      |> Repo.update!()

      assert Meetings.forget_video_room(meeting) == :ok

      assert %{video_room_id: "888", meeting_url: ^url, location: ^url} = Repo.reload!(meeting)
    end
  end

  defp moved_to_phone(meeting) do
    meeting
    |> Changeset.change(
      video_room_id: nil,
      meeting_url: nil,
      location_kind: :phone,
      location: "+44 20 7946 0000"
    )
    |> Repo.update!()
  end
end
