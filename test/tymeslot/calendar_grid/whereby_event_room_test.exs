defmodule Tymeslot.CalendarGrid.WherebyEventRoomTest do
  @moduledoc """
  Events created on the calendar grid with Whereby get a room that is recorded,
  so it can be deleted with its event, whether the event lasts all day or
  repeats without end.

  The calendar provider and the HTTP client (playing Whereby) are stubbed.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :calendar
  @moduletag :video
  @moduletag :integration
  @moduletag sync: :mox_global

  import Mox

  alias Tymeslot.CalendarGrid.EventCreation
  alias Tymeslot.CalendarGrid.EventVideoRoomSchema
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Calendar.CreatedEvent

  @room_url "https://example.whereby.com/4f1c2d"

  setup :set_mox_global
  setup :verify_on_exit!

  for {kind, all_day, start_at, end_at, rule} <- [
        {"an all-day event", true, ~D[2027-10-01], ~D[2027-10-03], nil},
        {"an endless weekly series", false, ~U[2027-10-04 09:00:00Z], ~U[2027-10-04 09:30:00Z],
         "FREQ=WEEKLY;BYDAY=MO"}
      ] do
    test "#{kind} gets a recorded room that lasts for years" do
      user = insert(:user)
      calendar = insert(:calendar_integration, user: user, is_active: true)
      whereby = insert(:whereby_video_integration, user: user)
      test = self()

      expect(HTTPClientMock, :post, fn _url, body, _headers, _opts ->
        send(test, {:created, Jason.decode!(body)})

        {:ok,
         %Req.Response{status: 201, body: %{"meetingId" => "grid-room", "roomUrl" => @room_url}}}
      end)

      expect(Tymeslot.CalendarMock, :create_event, fn _event_data, _context ->
        {:ok, CreatedEvent.new("grid-uid")}
      end)

      payload = %{
        creating: %{
          title: "Offsite",
          integration_id: calendar.id,
          calendar_id: "primary",
          attendees: [],
          all_day: unquote(all_day),
          recurrence_rule: unquote(rule),
          video_integration_id: whereby.id
        },
        user_id: user.id,
        all_day: unquote(all_day),
        start_at: unquote(Macro.escape(start_at)),
        end_at: unquote(Macro.escape(end_at))
      }

      assert {:ok, %{video_room_id: "grid-room"}} = EventCreation.run_create_event(payload)

      assert_received {:created, %{"endDate" => end_date}}
      assert {:ok, end_date, 0} = DateTime.from_iso8601(end_date)
      assert DateTime.after?(end_date, DateTime.add(DateTime.utc_now(), 9 * 365, :day))

      assert %EventVideoRoomSchema{} = Repo.get_by(EventVideoRoomSchema, room_id: "grid-room")
    end
  end
end
