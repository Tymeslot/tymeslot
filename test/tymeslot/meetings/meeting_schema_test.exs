defmodule Tymeslot.Meetings.MeetingSchemaTest do
  use Tymeslot.DataCase, async: true

  @moduletag :database
  @moduletag :schema

  alias Ecto.{Changeset, UUID}
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting
  alias Tymeslot.Meetings.UniqueInvitation

  @valid_base_attrs %{
    uid: "test-uid-123",
    title: "Test Meeting",
    start_time: ~U[2024-01-01 10:00:00Z],
    end_time: ~U[2024-01-01 11:00:00Z],
    organizer_name: "Test Organizer",
    organizer_email: "organizer@test.com",
    attendee_name: "Test Attendee",
    attendee_email: "attendee@test.com"
  }

  describe "custom_fields_snapshot and custom_field_answers" do
    test "custom_fields_snapshot defaults to empty list when omitted from the changeset" do
      cs = Meeting.changeset(%Meeting{}, @valid_base_attrs)

      assert cs.valid?
      assert Changeset.get_field(cs, :custom_fields_snapshot) == []
    end

    test "custom_field_answers defaults to empty map when omitted from the changeset" do
      cs = Meeting.changeset(%Meeting{}, @valid_base_attrs)

      assert cs.valid?
      assert Changeset.get_field(cs, :custom_field_answers) == %{}
    end

    test "changeset accepts a snapshot and answers map" do
      field_id = UUID.generate()
      snap = [%{"id" => field_id, "type" => "short_text", "label" => "Company"}]
      ans = %{field_id => "Acme"}

      attrs =
        Map.merge(@valid_base_attrs, %{
          custom_fields_snapshot: snap,
          custom_field_answers: ans
        })

      cs = Meeting.changeset(%Meeting{}, attrs)

      assert cs.valid?
      assert Changeset.get_field(cs, :custom_fields_snapshot) == snap
      assert Changeset.get_field(cs, :custom_field_answers) == ans
    end
  end

  describe "calendar_uid" do
    # The uid is the booking's cancel/reschedule capability; the calendar uid
    # is what external calendars see, so it must not be derivable from it.
    test "a new meeting gets a calendar uid of its own" do
      cs = Meeting.changeset(%Meeting{}, @valid_base_attrs)

      assert cs.valid?
      calendar_uid = Changeset.get_change(cs, :calendar_uid)
      assert {:ok, _uuid} = UUID.cast(calendar_uid)
      refute calendar_uid == @valid_base_attrs.uid
    end

    test "two new meetings never share one" do
      first = Meeting.changeset(%Meeting{}, @valid_base_attrs)
      second = Meeting.changeset(%Meeting{}, @valid_base_attrs)

      refute Changeset.get_change(first, :calendar_uid) ==
               Changeset.get_change(second, :calendar_uid)
    end

    # Rotating it would orphan the event already written under it; a
    # reschedule has to update that event, not lose it.
    test "an existing meeting keeps its calendar uid through an update" do
      meeting = insert(:meeting)

      {:ok, updated} =
        meeting
        |> Meeting.changeset(%{
          start_time: DateTime.add(meeting.start_time, 3600, :second),
          end_time: DateTime.add(meeting.end_time, 3600, :second)
        })
        |> Repo.update()

      assert updated.calendar_uid == meeting.calendar_uid
    end

    test "is unique across meetings" do
      existing = insert(:meeting)

      assert {:error, changeset} =
               %Meeting{}
               |> Meeting.changeset(
                 Map.put(@valid_base_attrs, :calendar_uid, existing.calendar_uid)
               )
               |> Repo.insert()

      assert {"has already been taken", _meta} = changeset.errors[:calendar_uid]
    end
  end

  describe "seen_calendar_end_time" do
    # Its calendar event is written with the meeting's own end, so a sync that
    # later reads a different one is reading a change the host made.
    test "a new meeting starts from its own end" do
      cs = Meeting.changeset(%Meeting{}, @valid_base_attrs)

      assert Changeset.get_change(cs, :seen_calendar_end_time) == @valid_base_attrs.end_time
    end

    # What a sync recorded is the calendar's end, which an update to the
    # meeting does not change.
    test "an update leaves the recorded end alone" do
      meeting = insert(:meeting)

      cs = Meeting.changeset(meeting, %{end_time: DateTime.add(meeting.end_time, 1800)})

      refute Changeset.changed?(cs, :seen_calendar_end_time)
    end
  end

  describe "accepted_calendar_start_time" do
    # Accepted beside the start the meeting had; once it has another, a
    # calendar still showing the accepted one disagrees with it.
    test "is forgotten when the meeting is given a new start" do
      meeting = insert(:meeting, accepted_calendar_start_time: ~U[2030-06-04 15:00:00Z])

      cs =
        Meeting.changeset(meeting, %{
          start_time: DateTime.add(meeting.start_time, 3600),
          end_time: DateTime.add(meeting.end_time, 3600)
        })

      assert Changeset.fetch_change(cs, :accepted_calendar_start_time) == {:ok, nil}
    end

    test "is kept by an update that leaves the start alone" do
      meeting = insert(:meeting, accepted_calendar_start_time: ~U[2030-06-04 15:00:00Z])

      cs = Meeting.changeset(meeting, %{end_time: DateTime.add(meeting.end_time, 1800)})

      refute Changeset.changed?(cs, :accepted_calendar_start_time)
    end
  end

  describe "title, summary and meeting_type" do
    test "each takes the 255 codepoints its column holds, and no more" do
      for field <- [:title, :summary, :meeting_type] do
        longest = Map.put(@valid_base_attrs, field, String.duplicate("a", 255))
        assert Meeting.changeset(%Meeting{}, longest).valid?

        too_long = Map.put(@valid_base_attrs, field, String.duplicate("a", 256))
        cs = Meeting.changeset(%Meeting{}, too_long)
        assert [{^field, {_message, opts}}] = cs.errors
        assert %{kind: :max, count: 255} = Map.new(opts)
      end
    end
  end

  describe "provider_event_id" do
    test "accepts an id at Google's 1024-character maximum" do
      attrs = Map.put(@valid_base_attrs, :provider_event_id, String.duplicate("a", 1024))

      cs = Meeting.changeset(%Meeting{}, attrs)

      assert cs.valid?
    end

    test "rejects an id longer than 1024 characters with a changeset error" do
      attrs = Map.put(@valid_base_attrs, :provider_event_id, String.duplicate("a", 1025))

      cs = Meeting.changeset(%Meeting{}, attrs)

      refute cs.valid?
      assert %{provider_event_id: [_message]} = errors_on(cs)
    end
  end

  describe "business logic" do
    test "prevents meetings with end time before start time" do
      attrs = %{
        uid: "test-uid-123",
        title: "Invalid Meeting",
        start_time: ~U[2024-01-01 11:00:00Z],
        end_time: ~U[2024-01-01 10:00:00Z],
        organizer_name: "Test Organizer",
        organizer_email: "organizer@test.com",
        attendee_name: "Test Attendee",
        attendee_email: "attendee@test.com"
      }

      changeset = Meeting.changeset(%Meeting{}, attrs)
      refute changeset.valid?
      assert "must be after start time" in errors_on(changeset).end_time
    end

    test "calculates duration from start and end times" do
      attrs = %{
        uid: "test-uid-123",
        title: "Test Meeting",
        start_time: ~U[2024-01-01 10:00:00Z],
        end_time: ~U[2024-01-01 11:30:00Z],
        organizer_name: "Test Organizer",
        organizer_email: "organizer@test.com",
        attendee_name: "Test Attendee",
        attendee_email: "attendee@test.com"
      }

      changeset = Meeting.changeset(%Meeting{}, attrs)
      assert changeset.changes.duration == 90
    end
  end

  describe "status enum" do
    test "accepts awaiting_payment" do
      changeset = Meeting.changeset(%Meeting{}, %{status: :awaiting_payment})

      refute Map.has_key?(errors_on(changeset), :status)
    end

    test "accepts expired" do
      changeset = Meeting.changeset(%Meeting{}, %{status: :expired})

      refute Map.has_key?(errors_on(changeset), :status)
    end

    test "rejects unknown status" do
      changeset = Meeting.changeset(%Meeting{}, %{status: "not_a_real_status"})

      assert "is invalid" in errors_on(changeset).status
    end
  end

  describe "venue" do
    # A venue can be deleted between a booking resolving it and the meeting
    # row being written.
    test "a venue that no longer exists is a changeset error, not a raise" do
      venue = insert(:venue)
      Repo.delete!(venue)

      assert {:error, changeset} =
               %Meeting{}
               |> Meeting.changeset(Map.put(@valid_base_attrs, :venue_id, venue.id))
               |> Repo.insert()

      assert {"does not exist", _meta} = changeset.errors[:venue_id]
    end
  end

  # Group seat booking retries on this, and the booking flow answers it as a
  # taken slot. A real collision, so the test also pins the constraint the
  # changeset declares.
  describe "unique_slot_violation?/1" do
    test "recognises a write refused by the organiser's unique slot index" do
      user = insert(:user)
      existing = insert(:meeting, organizer_user_id: user.id, status: :confirmed)

      {:error, changeset} =
        %Meeting{}
        |> Meeting.changeset(
          %{
            @valid_base_attrs
            | uid: UUID.generate(),
              start_time: existing.start_time,
              end_time: existing.end_time
          }
          |> Map.put(:organizer_user_id, user.id)
          |> Map.put(:status, :confirmed)
        )
        |> Repo.insert()

      assert Meeting.unique_slot_violation?(changeset)
    end

    test "ignores any other unique constraint" do
      changeset =
        %Meeting{}
        |> Changeset.change()
        |> Changeset.add_error(:uid, "has already been taken",
          constraint: :unique,
          constraint_name: "meetings_uid_index"
        )

      refute Meeting.unique_slot_violation?(changeset)
    end
  end

  describe "UniqueInvitation.unavailable?/1" do
    test "recognises an insert naming an invitation that no longer exists" do
      user = insert(:user)

      {:error, changeset} =
        %Meeting{}
        |> Meeting.changeset(
          @valid_base_attrs
          |> Map.put(:organizer_user_id, user.id)
          |> Map.put(:invitation_id, 0)
        )
        |> Repo.insert()

      assert UniqueInvitation.unavailable?(changeset)
      refute UniqueInvitation.violation?(changeset)
    end

    test "ignores any other constraint error" do
      changeset =
        %Meeting{}
        |> Changeset.change()
        |> Changeset.add_error(:uid, "has already been taken",
          constraint: :unique,
          constraint_name: "meetings_uid_index"
        )

      refute UniqueInvitation.unavailable?(changeset)
    end
  end
end
