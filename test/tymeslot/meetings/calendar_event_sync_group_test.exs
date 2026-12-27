defmodule Tymeslot.Meetings.CalendarEventSyncGroupTest do
  @moduledoc """
  The group-booking cases of `CalendarEventSync.create/2`: the mapping of a
  meeting with no attendee of its own, and the attendee list a group meeting
  writes to the organiser's calendar. Also the guests invited by email, on a
  group meeting's entry and a solo one's.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :meetings
  @moduletag :integration

  import Mox
  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Meetings.CalendarEventSync
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Workers.CalendarEventWorker

  setup :verify_on_exit!

  describe "create/2 for a group meeting" do
    test "persists the mapping for a group meeting, which carries no attendee" do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user)

      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          calendar_integration_id: integration.id,
          calendar_path: "primary",
          capacity: 4,
          attendee_name: nil,
          attendee_email: nil
        )

      expect(Tymeslot.CalendarMock, :create_event, fn _data, _ctx ->
        {:ok, CreatedEvent.provider_minted("google-group-event")}
      end)

      expect(Tymeslot.CalendarMock, :get_booking_integration_info, fn _ctx ->
        {:ok, %{integration_id: integration.id, calendar_path: "primary"}}
      end)

      assert :ok = CalendarEventSync.create(meeting.id, 1)

      updated_meeting = Repo.get(MeetingSchema, meeting.id)
      assert updated_meeting.calendar_integration_id == integration.id
      assert updated_meeting.provider_event_id == "google-group-event"
    end

    test "a group meeting lists every live participant in the organiser's event" do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user)

      meeting =
        insert(:group_meeting,
          organizer_user_id: user.id,
          calendar_integration_id: integration.id,
          calendar_path: "primary",
          capacity: 4
        )

      {:ok, _first} =
        ParticipantQueries.insert(%{
          meeting_id: meeting.id,
          name: "First Booker",
          email: "first@example.com",
          timezone: "Etc/UTC",
          locale: "en"
        })

      {:ok, _joiner} =
        ParticipantQueries.insert(%{
          meeting_id: meeting.id,
          name: "Later Joiner",
          email: "joiner@example.com",
          timezone: "Etc/UTC",
          locale: "en"
        })

      expect(Tymeslot.CalendarMock, :create_event, fn event_data, _ctx ->
        assert event_data.description =~ "Attendees (2):"
        assert event_data.description =~ "First Booker <first@example.com>"
        assert event_data.description =~ "Later Joiner <joiner@example.com>"
        {:ok, CreatedEvent.provider_minted("remote-uid-group")}
      end)

      expect(Tymeslot.CalendarMock, :get_booking_integration_info, fn _ctx ->
        {:ok, %{integration_id: integration.id, calendar_path: "primary"}}
      end)

      assert :ok = CalendarEventSync.create(meeting.id, 1)
    end

    # Issue #104: a concurrent update job (enqueued once the video room
    # attached) wrote the event first, so the create's `If-None-Match: *` 412s.
  end

  describe "a booking's guests invited by email" do
    setup do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user)

      attrs = [
        organizer_user_id: user.id,
        calendar_integration_id: integration.id,
        calendar_path: "primary",
        provider_event_id: "event-with-guests"
      ]

      %{attrs: attrs}
    end

    test "are on a group meeting's entry until they decline", %{attrs: attrs} do
      meeting = insert(:group_meeting, [capacity: 4] ++ attrs)
      ada = insert(:participant, meeting: meeting, name: "Ada", email: "ada@example.com")

      {:ok, [_gina, gus]} =
        Guests.create_for_participant(meeting.id, ada.id, ["gina@example.com", "gus@example.com"])

      assert update_entry(meeting) =~
               "Attendees (3):\nAda <ada@example.com> (3 people)\n" <>
                 "  + gina@example.com\n  + gus@example.com\n"

      assert update_after_decline(meeting, gus) =~
               "Attendees (2):\nAda <ada@example.com> (2 people)\n  + gina@example.com\n\n"
    end

    test "are on a solo meeting's entry until they decline", %{attrs: attrs} do
      meeting =
        insert(:meeting, [attendee_name: "Ada", attendee_email: "ada@example.com"] ++ attrs)

      {:ok, [_gina, gus]} =
        Guests.create_for_meeting(meeting.id, ["gina@example.com", "gus@example.com"])

      assert update_entry(meeting) =~
               "Attendee: Ada <ada@example.com> (3 people)\n" <>
                 "  + gina@example.com\n  + gus@example.com\n"

      assert update_after_decline(meeting, gus) =~
               "Attendee: Ada <ada@example.com> (2 people)\n  + gina@example.com\n\n"
    end
  end

  # The reply queues the update itself; what it then writes is the entry.
  defp update_after_decline(meeting, guest) do
    refute_enqueued(worker: CalendarEventWorker)
    assert {:ok, _declined} = Guests.record_rsvp(guest.rsvp_token, :declined)

    assert_enqueued(
      worker: CalendarEventWorker,
      args: %{"action" => "update", "meeting_id" => meeting.id}
    )

    update_entry(meeting)
  end

  defp update_entry(meeting) do
    test = self()

    expect(Tymeslot.CalendarMock, :update_event, fn "event-with-guests", event_data, _ctx ->
      send(test, {:written, event_data.description})
      :ok
    end)

    assert :ok = CalendarEventSync.update(meeting.id, 1)
    assert_received {:written, description}
    description
  end
end
