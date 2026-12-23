defmodule Tymeslot.MeetingTypes.BookerChangesTest do
  @moduledoc """
  A meeting type that leaves changes to the host
  (`allow_booker_changes: false`): its booker can neither cancel nor move the
  booking from the public links, their emails leave those links out, and the
  host keeps every action. The setting is on by default, so no other type
  changes.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :meeting_types
  @moduletag :bookings

  import Tymeslot.MeetingTestHelpers

  alias Ecto.Changeset
  alias Ecto.UUID
  alias Tymeslot.Bookings.Orchestrator
  alias Tymeslot.Bookings.Policy
  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.Emails.AppointmentBuilder
  alias Tymeslot.Emails.Templates.AppointmentReminder
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.Cancellation
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.MeetingTypes.BookerChanges
  alias Tymeslot.MeetingTypes.MeetingTypeSchema

  defp booking(allowed?, meeting_attrs \\ %{}) do
    %{user: user} =
      create_user_with_profile(%{username: "host-#{System.unique_integer([:positive])}"})

    meeting_type = insert(:meeting_type, user: user, allow_booker_changes: allowed?)

    meeting =
      insert_meeting_for_user(user, Map.put(meeting_attrs, :meeting_type_id, meeting_type.id))

    %{user: user, meeting_type: meeting_type, meeting: meeting}
  end

  describe "the default" do
    test "a meeting type lets bookers make changes unless the host turns it off" do
      assert %MeetingTypeSchema{}.allow_booker_changes == true
      assert BookerChanges.allowed?(booking(true).meeting)
    end

    test "a booking without a meeting type keeps the default" do
      %{user: user} = create_user_with_profile()

      assert BookerChanges.allowed?(insert_meeting_for_user(user, %{meeting_type_id: nil}))
    end
  end

  describe "with booker changes off" do
    test "the booker may neither cancel nor move the booking" do
      %{meeting: meeting} = booking(false)

      refute BookerChanges.allowed?(meeting)
      assert Policy.can_booker_cancel?(meeting) == {:error, :changes_by_host}
      assert Policy.can_booker_reschedule?(meeting) == {:error, :changes_by_host}
    end

    test "the public cancel is refused and the booking stays" do
      %{meeting: meeting} = booking(false)

      assert Meetings.cancel_meeting(meeting) == {:error, :changes_by_host}
      assert {:ok, %{status: :confirmed}} = MeetingQueries.get_meeting(meeting.id)
    end

    test "the public reschedule page is refused" do
      %{user: user, meeting: meeting} = booking(false)

      assert Orchestrator.get_meeting_for_reschedule(meeting.uid, user.id) ==
               {:error, :changes_by_host}
    end

    test "a new time submitted from a page opened before the setting was turned off is refused" do
      %{user: user, meeting_type: meeting_type, meeting: meeting} = booking(true)

      assert {:ok, _meeting} = Orchestrator.get_meeting_for_reschedule(meeting.uid, user.id)

      meeting_type |> Changeset.change(allow_booker_changes: false) |> Repo.update!()

      new_time = %{
        date: Date.utc_today() |> Date.add(7) |> Date.to_string(),
        time: "2:00 PM",
        duration: "60min",
        user_timezone: "Etc/UTC"
      }

      assert Reschedule.execute(meeting.uid, new_time, user.id) == {:error, :changes_by_host}
      assert Repo.reload!(meeting).start_time == meeting.start_time
    end

    test "the host still cancels from the dashboard" do
      %{user: user, meeting: meeting} = booking(false)

      assert {:ok, _cancelled} = Cancellation.cancel(meeting, user.id, :none)
      assert {:ok, %{status: :cancelled}} = MeetingQueries.get_meeting(meeting.id)
    end

    test "the host may still ask for a new time, and the booker may then pick one" do
      %{meeting: meeting} = booking(false)

      assert Policy.can_request_reschedule?(meeting) == :ok

      asked = %{
        meeting
        | status: :reschedule_requested,
          reschedule_requested_at: DateTime.utc_now(:second)
      }

      assert Policy.can_booker_reschedule?(asked) == :ok
      assert Policy.can_booker_cancel?(asked) == {:error, :changes_by_host}
    end

    test "a group seat and a session of a series keep their own links" do
      %{meeting: meeting} = booking(false)

      assert BookerChanges.allowed?(%{meeting | capacity: 3})
      assert BookerChanges.allowed?(%{meeting | series_id: UUID.generate()})
    end

    test "another host's meeting type is never read" do
      %{meeting_type: meeting_type} = booking(false)
      %{user: other} = create_user_with_profile()

      meeting = insert_meeting_for_user(other, %{meeting_type_id: meeting_type.id})

      assert BookerChanges.allowed?(meeting)
    end
  end

  describe "the booking emails" do
    test "leave out the cancel and reschedule links when changes are off" do
      details = AppointmentBuilder.from_meeting(booking(false).meeting)

      assert details.cancel_url == nil
      assert details.reschedule_url == nil
    end

    test "give the host a link to the booking in their dashboard instead" do
      %{meeting: meeting} = booking(false)

      copy =
        meeting |> AppointmentBuilder.from_meeting() |> AppointmentBuilder.organizer_copy(meeting)

      email = AppointmentReminder.render(:organizer, copy.organizer_email, copy)

      assert copy.dashboard_url =~ "/dashboard/meetings?meeting=#{meeting.id}"
      assert email.html_body =~ "/dashboard/meetings?meeting=#{meeting.id}"
      assert email.text_body =~ copy.dashboard_url
    end

    test "give the host no dashboard link while the booking links are there" do
      %{meeting: meeting} = booking(true)

      copy =
        meeting |> AppointmentBuilder.from_meeting() |> AppointmentBuilder.organizer_copy(meeting)

      refute Map.has_key?(copy, :dashboard_url)
      assert copy.cancel_url =~ "/cancel"
    end

    test "keep them when changes are on" do
      %{meeting: meeting} = booking(true)
      details = AppointmentBuilder.from_meeting(meeting)

      assert details.cancel_url =~ "/meeting/#{meeting.uid}/cancel"
      assert details.reschedule_url =~ "/meeting/#{meeting.uid}/reschedule"
    end
  end
end
