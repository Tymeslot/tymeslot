defmodule Tymeslot.Meetings.CalendarEventReplacementTest do
  use Tymeslot.DataCase, async: true

  @moduletag :meetings
  @moduletag :integration

  import Mox
  import Tymeslot.WorkerTestHelpers

  alias Ecto.UUID
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Meetings.CalendarEventReplacement
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Test.CalDAVAccountStub

  setup :verify_on_exit!
  setup {CalDAVAccountStub, :stub_without_events}

  describe "replace/3" do
    setup do
      %{integration: integration, meeting: meeting} = setup_calendar_scenario()

      {:ok, meeting} =
        MeetingQueries.update_meeting(meeting, %{provider_event_id: "teams-event"})

      %{integration: integration, meeting: meeting}
    end

    test "on a retry after the new event was recorded, only deletes the old one", %{
      meeting: meeting
    } do
      {:ok, meeting} =
        MeetingQueries.update_meeting(meeting, %{provider_event_id: "replacement-event"})

      expect(Tymeslot.CalendarMock, :delete_event, fn "teams-event", _ctx, _opts -> :ok end)

      assert :skipped = CalendarEventReplacement.replace(meeting.id, "teams-event", 2)
      assert Repo.get!(MeetingSchema, meeting.id).provider_event_id == "replacement-event"
    end

    test "keeps the new event recorded when deleting the old one fails, for the retry", %{
      integration: integration,
      meeting: meeting
    } do
      expect(Tymeslot.CalendarMock, :create_event, fn _data, _ctx ->
        {:ok, CreatedEvent.provider_minted("replacement-event")}
      end)

      expect(Tymeslot.CalendarMock, :get_booking_integration_info, fn _ctx ->
        {:ok, %{integration_id: integration.id, calendar_path: "primary"}}
      end)

      expect(Tymeslot.CalendarMock, :delete_event, fn "teams-event", _ctx, _opts ->
        {:error, :connection_failed}
      end)

      assert {:error, :connection_failed} =
               CalendarEventReplacement.replace(meeting.id, "teams-event", 1)

      assert Repo.get!(MeetingSchema, meeting.id).provider_event_id == "replacement-event"
    end

    test "retries once the server accepts the login again, whichever write it refused", %{
      integration: integration,
      meeting: meeting
    } do
      expect(Tymeslot.CalendarMock, :create_event, fn _data, _ctx ->
        {:error, {:unauthorized, sent_to(integration)}}
      end)

      assert {:error, :login_refused} =
               CalendarEventReplacement.replace(meeting.id, "teams-event", 1)

      {:ok, meeting} =
        MeetingQueries.update_meeting(meeting, %{provider_event_id: "replacement-event"})

      expect(Tymeslot.CalendarMock, :delete_event, fn "teams-event", _ctx, _opts ->
        {:error, :unauthorized}
      end)

      assert {:error, :login_refused} =
               CalendarEventReplacement.replace(meeting.id, "teams-event", 2)
    end

    test "records the new event even with no booking integration to name", %{meeting: meeting} do
      expect(Tymeslot.CalendarMock, :create_event, fn _data, _ctx ->
        {:ok, CreatedEvent.provider_minted("replacement-event")}
      end)

      expect(Tymeslot.CalendarMock, :get_booking_integration_info, fn _ctx ->
        {:error, :no_integration}
      end)

      expect(Tymeslot.CalendarMock, :delete_event, fn "teams-event", _ctx, _opts -> :ok end)

      assert :ok = CalendarEventReplacement.replace(meeting.id, "teams-event", 1)
      assert Repo.get!(MeetingSchema, meeting.id).provider_event_id == "replacement-event"
    end

    test "updates rather than replaces an event that holds a room again", %{meeting: meeting} do
      {:ok, meeting} =
        MeetingQueries.update_meeting(meeting, %{video_room_id: "teams-event"})

      expect(Tymeslot.CalendarMock, :update_event, fn "teams-event", _data, _ctx -> :ok end)

      assert :ok = CalendarEventReplacement.replace(meeting.id, "teams-event", 1)
      assert Repo.get!(MeetingSchema, meeting.id).provider_event_id == "teams-event"
    end

    # The video queue does not wait for the calendar queue: a room job can
    # switch Teams on for the old event again, and record it, while the new
    # event is being written. The meeting is then re-read under its lock.
    test "deletes the new event and updates the old one when a room is attached to it meanwhile",
         %{meeting: meeting} do
      expect(Tymeslot.CalendarMock, :create_event, fn _data, _ctx ->
        {:ok, _meeting} = MeetingQueries.update_meeting(meeting, %{video_room_id: "teams-event"})
        {:ok, CreatedEvent.provider_minted("replacement-event")}
      end)

      expect(Tymeslot.CalendarMock, :delete_event, fn "replacement-event", _ctx, _opts -> :ok end)
      expect(Tymeslot.CalendarMock, :update_event, fn "teams-event", _data, _ctx -> :ok end)

      assert :ok = CalendarEventReplacement.replace(meeting.id, "teams-event", 1)

      assert %{provider_event_id: "teams-event", video_room_id: "teams-event"} =
               Repo.get!(MeetingSchema, meeting.id)
    end

    test "deletes the new event when the meeting is cancelled while it is written", %{
      meeting: meeting
    } do
      expect(Tymeslot.CalendarMock, :create_event, fn _data, _ctx ->
        {:ok, _meeting} = MeetingQueries.update_meeting(meeting, %{status: :cancelled})
        {:ok, CreatedEvent.provider_minted("replacement-event")}
      end)

      expect(Tymeslot.CalendarMock, :delete_event, fn "replacement-event", _ctx, _opts -> :ok end)
      expect(Tymeslot.CalendarMock, :delete_event, fn "teams-event", _ctx, _opts -> :ok end)

      assert :skipped = CalendarEventReplacement.replace(meeting.id, "teams-event", 1)
      assert Repo.get!(MeetingSchema, meeting.id).provider_event_id == "teams-event"
    end

    test "deletes the new event when the meeting is deleted while it is written", %{
      meeting: meeting
    } do
      expect(Tymeslot.CalendarMock, :create_event, fn _data, _ctx ->
        {:ok, _deleted} = Repo.delete(meeting)
        {:ok, CreatedEvent.provider_minted("replacement-event")}
      end)

      # Once, for the new event: the old one stays with the meeting's deletion.
      expect(Tymeslot.CalendarMock, :delete_event, fn "replacement-event", _ctx, _opts -> :ok end)

      assert {:error, :meeting_not_found} =
               CalendarEventReplacement.replace(meeting.id, "teams-event", 1)
    end

    # Two replacements of one event, the second queued behind the first: the
    # second finds the meeting on the first's new event and has nothing left
    # to write, and the old event it deletes is already gone.
    test "a second replacement of the same event creates nothing", %{
      integration: integration,
      meeting: meeting
    } do
      expect(Tymeslot.CalendarMock, :create_event, fn _data, _ctx ->
        {:ok, CreatedEvent.provider_minted("replacement-event")}
      end)

      expect(Tymeslot.CalendarMock, :get_booking_integration_info, fn _ctx ->
        {:ok, %{integration_id: integration.id, calendar_path: "primary"}}
      end)

      expect(Tymeslot.CalendarMock, :delete_event, fn "teams-event", _ctx, _opts -> :ok end)
      assert :ok = CalendarEventReplacement.replace(meeting.id, "teams-event", 1)

      expect(Tymeslot.CalendarMock, :delete_event, fn "teams-event", _ctx, _opts ->
        {:error, :not_found}
      end)

      assert :skipped = CalendarEventReplacement.replace(meeting.id, "teams-event", 1)
      assert Repo.get!(MeetingSchema, meeting.id).provider_event_id == "replacement-event"
    end

    test "returns {:error, :meeting_not_found} for a meeting deleted in the meantime" do
      # Any calendar call would fail the test: none is expected.
      assert {:error, :meeting_not_found} =
               CalendarEventReplacement.replace(UUID.generate(), "teams-event", 1)
    end

    test "writes nothing for a meeting cancelled in the meantime, and deletes what it may have",
         %{
           meeting: meeting
         } do
      {:ok, meeting} = MeetingQueries.update_meeting(meeting, %{status: :cancelled})
      key = "#{meeting.id}:teams-event"

      expect(Tymeslot.CalendarMock, :delete_event, fn "teams-event", _ctx, opts ->
        assert opts[:creation_key] == key
        {:error, :not_found}
      end)

      assert :skipped = CalendarEventReplacement.replace(meeting.id, "teams-event", 1)
      assert Repo.get!(MeetingSchema, meeting.id).provider_event_id == "teams-event"
    end
  end
end
