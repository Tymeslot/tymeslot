defmodule Tymeslot.Webhooks.PayloadBuilderTest do
  use Tymeslot.DataCase, async: true

  @moduletag :unit
  @moduletag :webhooks

  import Tymeslot.Factory

  alias Ecto.UUID
  alias Tymeslot.Meetings.ApprovalToken
  alias Tymeslot.Meetings.GuestSchema
  alias Tymeslot.Webhooks.PayloadBuilder
  alias TymeslotWeb.Endpoint

  describe "build_payload/3" do
    test "includes the event type, a timestamp, and webhook_id at the top level" do
      meeting = build(:meeting)
      payload = PayloadBuilder.build_payload("meeting.created", meeting, "42")

      assert payload.event == "meeting.created"
      assert {:ok, _dt, _offset} = DateTime.from_iso8601(payload.timestamp)
      assert payload.webhook_id == "42"
    end

    test "nests meeting data under data.meeting" do
      meeting = build(:meeting)
      payload = PayloadBuilder.build_payload("meeting.created", meeting, "1")

      assert payload.data.meeting.id == meeting.id
      assert payload.data.meeting.title == meeting.title
      assert payload.data.meeting.status == "confirmed"
    end

    test "includes organizer data from the meeting" do
      meeting = build(:meeting, organizer_name: "Alice", organizer_email: "alice@example.com")
      payload = PayloadBuilder.build_payload("meeting.created", meeting, "1")

      organizer = payload.data.meeting.organizer
      assert organizer.name == "Alice"
      assert organizer.email == "alice@example.com"
    end

    test "includes attendee data from the meeting" do
      meeting =
        build(:meeting,
          attendee_name: "Bob",
          attendee_email: "bob@example.com",
          attendee_timezone: "Europe/London"
        )

      payload = PayloadBuilder.build_payload("meeting.created", meeting, "1")

      attendee = payload.data.meeting.attendee
      assert attendee.name == "Bob"
      assert attendee.email == "bob@example.com"
      assert attendee.timezone == "Europe/London"
    end

    test "includes booking URLs built now, not the stored copy" do
      meeting =
        build(:meeting,
          id: UUID.generate(),
          view_url: "https://example.com/view",
          cancel_url: "https://example.com/cancel",
          reschedule_url: "https://example.com/reschedule"
        )

      payload = PayloadBuilder.build_payload("meeting.created", meeting, "1")

      base = Endpoint.url() <> "/meeting/#{meeting.uid}"
      urls = payload.data.meeting.urls
      # The view link is the host's, to the booking in their dashboard.
      assert urls.view == Endpoint.url() <> "/dashboard/meetings?meeting=#{meeting.id}"
      assert urls.cancel == base <> "/cancel"
      assert urls.reschedule == base <> "/reschedule"
    end

    test "leaves out the links a booker may not use when changes are left to the host" do
      user = insert(:user)
      meeting_type = insert(:meeting_type, user: user, allow_booker_changes: false)

      meeting =
        insert(:meeting, organizer_user_id: user.id, meeting_type_id: meeting_type.id)

      urls = PayloadBuilder.build_payload("meeting.created", meeting, "1").data.meeting.urls

      assert urls.cancel == nil
      assert urls.reschedule == nil
      assert urls.view =~ "/dashboard/meetings?meeting=#{meeting.id}"

      asked = %{
        meeting
        | status: :reschedule_requested,
          reschedule_requested_at: DateTime.utc_now(:second)
      }

      urls = PayloadBuilder.build_payload("meeting.rescheduled", asked, "1").data.meeting.urls

      assert urls.cancel == nil
      assert urls.reschedule =~ "/meeting/#{meeting.uid}/reschedule"
    end

    test "includes video data when video room is enabled" do
      meeting =
        build(:meeting,
          video_room_enabled: true,
          video_room_id: "room-123",
          organizer_video_url: "https://video.example.com/host",
          attendee_video_url: "https://video.example.com/guest"
        )

      payload = PayloadBuilder.build_payload("meeting.created", meeting, "1")

      video = payload.data.meeting.video
      assert video.enabled == true
      assert video.room_id == "room-123"
      assert video.organizer_url == "https://video.example.com/host"
      assert video.attendee_url == "https://video.example.com/guest"
    end

    test "omits room details when video is not enabled" do
      meeting = build(:meeting, video_room_enabled: false)
      payload = PayloadBuilder.build_payload("meeting.created", meeting, "1")

      assert payload.data.meeting.video == %{enabled: false}
    end

    test "includes cancellation data for cancelled meetings" do
      cancelled_at = ~U[2026-01-15 10:00:00Z]

      meeting =
        build(:meeting,
          status: :cancelled,
          cancelled_at: cancelled_at,
          cancellation_reason: "Schedule conflict"
        )

      payload = PayloadBuilder.build_payload("meeting.cancelled", meeting, "1")

      cancellation = payload.data.meeting.cancellation
      assert cancellation.reason == "Schedule conflict"
      assert cancellation.cancelled_at == "2026-01-15T10:00:00Z"
    end

    test "does not include cancellation data for non-cancelled meetings" do
      meeting = build(:meeting, status: :confirmed)
      payload = PayloadBuilder.build_payload("meeting.created", meeting, "1")

      refute Map.has_key?(payload.data.meeting, :cancellation)
    end

    test "handles nil cancelled_at and nil reason for cancelled meetings without crashing" do
      meeting =
        build(:meeting,
          status: :cancelled,
          cancelled_at: nil,
          cancellation_reason: nil
        )

      payload = PayloadBuilder.build_payload("meeting.cancelled", meeting, "1")

      cancellation = payload.data.meeting.cancellation
      assert is_nil(cancellation.cancelled_at)
      assert is_nil(cancellation.reason)
    end

    test "carries the host's decline reason under decline, not the unrelated cancellation_reason" do
      resolved_at = ~U[2026-01-15 10:00:00Z]

      meeting =
        build(:meeting,
          status: :cancelled,
          approval_requested_at: ~U[2026-01-14 09:00:00Z],
          approval_deadline_at: ~U[2026-01-15 09:00:00Z],
          approval_resolved_at: resolved_at,
          approval_declined_at: resolved_at,
          decline_reason: "Not available for this project",
          cancellation_reason: nil
        )

      payload = PayloadBuilder.build_payload("meeting.declined", meeting, "1")

      refute Map.has_key?(payload.data.meeting, :cancellation)
      decline = payload.data.meeting.decline
      assert decline.reason == "Not available for this project"
      assert decline.declined_at == "2026-01-15T10:00:00Z"
    end

    test "reports an ordinary cancellation as cancellation, not decline, when the host never held it for approval" do
      meeting =
        build(:meeting,
          status: :cancelled,
          approval_resolved_at: nil,
          cancellation_reason: "Schedule conflict"
        )

      payload = PayloadBuilder.build_payload("meeting.cancelled", meeting, "1")

      refute Map.has_key?(payload.data.meeting, :decline)
      assert payload.data.meeting.cancellation.reason == "Schedule conflict"
    end

    test "reports an approved-then-cancelled meeting as a cancellation, not a decline" do
      # `approval_resolved_at` is stamped by an approval too, so a booking the
      # host approved and the attendee later cancelled carries it for the rest
      # of its life. Reading that field as "declined" would ship a decline
      # block for an ordinary cancellation and drop the `cancellation` key
      # subscribers already parse.
      meeting =
        build(:meeting,
          status: :cancelled,
          approval_requested_at: ~U[2026-01-14 09:00:00Z],
          approval_deadline_at: ~U[2026-01-15 09:00:00Z],
          approval_resolved_at: ~U[2026-01-14 10:00:00Z],
          approval_declined_at: nil,
          cancelled_at: ~U[2026-01-14 18:00:00Z],
          cancellation_reason: "Something came up"
        )

      payload = PayloadBuilder.build_payload("meeting.cancelled", meeting, "1")

      refute Map.has_key?(payload.data.meeting, :decline)
      assert payload.data.meeting.cancellation.reason == "Something came up"
      assert payload.data.meeting.cancellation.cancelled_at == "2026-01-14T18:00:00Z"
    end

    test "includes the approval deadline on a booking request" do
      meeting =
        build(:meeting,
          status: :awaiting_approval,
          approval_requested_at: ~U[2026-01-14 09:00:00Z],
          approval_deadline_at: ~U[2026-01-15 09:00:00Z]
        )

      payload = PayloadBuilder.build_payload("meeting.requested", meeting, "1")

      approval = payload.data.meeting.approval
      assert approval.requested_at == "2026-01-14T09:00:00Z"
      assert approval.deadline_at == "2026-01-15T09:00:00Z"
      assert is_nil(approval.resolved_at)
    end

    test "links a booking request that waits for an answer to its review page" do
      meeting =
        insert(:meeting,
          status: :awaiting_approval,
          organizer_user_id: insert(:user).id,
          approval_requested_at: ~U[2026-01-14 09:00:00Z],
          approval_deadline_at: ~U[2026-01-15 09:00:00Z]
        )

      payload = PayloadBuilder.build_payload("meeting.requested", meeting, "1")

      urls = payload.data.meeting.approval.urls
      assert urls.approve_url == urls.review_url <> "?intent=approve"
      assert urls.decline_url == urls.review_url <> "?intent=decline"

      assert [_base, token] = String.split(urls.review_url, "/meeting-request/")
      assert {:ok, verified} = ApprovalToken.verify(token)
      assert verified.id == meeting.id
    end

    test "leaves the review links out once a request is answered" do
      meeting =
        build(:meeting,
          status: :confirmed,
          approval_requested_at: ~U[2026-01-14 09:00:00Z],
          approval_deadline_at: ~U[2026-01-15 09:00:00Z],
          approval_resolved_at: ~U[2026-01-14 10:00:00Z]
        )

      payload = PayloadBuilder.build_payload("meeting.created", meeting, "1")

      refute Map.has_key?(payload.data.meeting.approval, :urls)
    end

    test "omits approval data for an ordinary booking that never needed approval" do
      meeting = build(:meeting, status: :confirmed, approval_requested_at: nil)

      payload = PayloadBuilder.build_payload("meeting.created", meeting, "1")

      refute Map.has_key?(payload.data.meeting, :approval)
    end

    test "handles nil video URLs when video room is enabled without crashing" do
      meeting =
        build(:meeting,
          video_room_enabled: true,
          video_room_id: "room-abc",
          organizer_video_url: nil,
          attendee_video_url: nil
        )

      payload = PayloadBuilder.build_payload("meeting.created", meeting, "1")

      video = payload.data.meeting.video
      assert video.enabled == true
      assert is_nil(video.organizer_url)
      assert is_nil(video.attendee_url)
    end
  end

  describe "build_payload/3: what the booker and the host wrote" do
    test "lists every question asked with its raw and rendered answer" do
      meeting =
        build(:meeting,
          custom_fields_snapshot: [
            %{"id" => "q1", "type" => "yes_no", "label" => "First call?"},
            %{"id" => "q2", "type" => "text", "label" => "Left blank"}
          ],
          custom_field_answers: %{"q1" => true}
        )

      payload = PayloadBuilder.build_payload("meeting.created", meeting, "1")

      assert payload.data.meeting.attendee.custom_field_answers == [
               %{id: "q1", label: "First call?", type: "yes_no", value: true, display: "Yes"},
               %{id: "q2", label: "Left blank", type: "text", value: nil, display: ""}
             ]
    end

    @company %{"id" => "company", "type" => "short_text", "label" => "Company"}
    @topics %{
      "id" => "topics",
      "type" => "multi_select",
      "label" => "Topics",
      "options" => [%{"key" => "design", "label" => "Design"}]
    }

    test "reports a question touched and then cleared as null" do
      assert [%{value: nil, display: ""}] = answers_for(@topics, [])
      assert [%{value: nil, display: ""}] = answers_for(@company, "")
      assert [%{value: nil, display: ""}] = answers_for(@company, " \n ")
    end

    test "passes a given answer through unchanged, false and zero included" do
      first_call = %{"id" => "first", "type" => "yes_no", "label" => "First call?"}
      team_size = %{"id" => "size", "type" => "number", "label" => "Team size"}

      assert [%{value: false, display: "No"}] = answers_for(first_call, false)
      assert [%{value: 0, display: "0"}] = answers_for(team_size, 0)
      assert [%{value: ["design"], display: "Design"}] = answers_for(@topics, ["design"])
      assert [%{value: " Acme "}] = answers_for(@company, " Acme ")
    end

    test "states what kind of place the location is" do
      meeting = build(:meeting, location: "1 High Street", location_kind: :in_person)

      payload = PayloadBuilder.build_payload("meeting.created", meeting, "1")

      assert payload.data.meeting.location_kind == "in_person"
    end

    test "carries the host's note to the guest" do
      meeting = build(:meeting, organizer_note: "Agenda attached")

      payload = PayloadBuilder.build_payload("meeting.created", meeting, "1")

      assert payload.data.meeting.organizer.note == "Agenda attached"
    end

    test "reads a meeting with no location kind as null" do
      payload =
        PayloadBuilder.build_payload("meeting.created", build(:meeting, location_kind: nil), "1")

      assert payload.data.meeting.location_kind == nil
    end
  end

  describe "build_payload/3 managed_by_host" do
    # A consumer must be able to tell a meeting only the host manages (Quick
    # Add without a main participant, a confirmed poll), whose attendee is
    # its first guest, from a booking someone made.
    test "is true for a meeting the host manages" do
      meeting = build(:meeting, managed_by_host: true)

      assert PayloadBuilder.build_payload("meeting.created", meeting, "1").data.meeting.managed_by_host ==
               true
    end

    test "is false for an ordinary booking" do
      meeting = build(:meeting)

      assert PayloadBuilder.build_payload("meeting.created", meeting, "1").data.meeting.managed_by_host ==
               false
    end
  end

  describe "build_payload/3 guests" do
    test "describes each guest the meeting was booked with" do
      meeting =
        build(:meeting,
          guests: [
            %GuestSchema{
              email: "colleague@example.com",
              name: "A Colleague",
              status: :accepted,
              responded_at: ~U[2026-09-01 10:00:00Z]
            }
          ]
        )

      payload = PayloadBuilder.build_payload("meeting.created", meeting, "1")

      assert [guest] = payload.data.meeting.guests
      assert guest.email == "colleague@example.com"
      assert guest.name == "A Colleague"
      assert guest.status == "accepted"
      assert guest.responded_at == "2026-09-01T10:00:00Z"
    end

    test "reports the number of guests booked for without an address" do
      payload =
        PayloadBuilder.build_payload("meeting.created", build(:meeting, unnamed_guests: 3), "t")

      assert payload.data.meeting.unnamed_guests == 3
    end

    test "reports an empty list for a meeting booked without guests" do
      meeting = build(:meeting, guests: [])

      payload = PayloadBuilder.build_payload("meeting.created", meeting, "1")

      assert payload.data.meeting.guests == []
    end

    test "reports an empty list rather than crashing on an unloaded association" do
      # The builder formats what it is handed. A caller that forgets to load the
      # association gets a payload that understates the meeting, which the
      # worker's own test is there to catch — not a 500 on the delivery path.
      meeting = build(:meeting)

      payload = PayloadBuilder.build_payload("meeting.created", meeting, "1")

      assert payload.data.meeting.guests == []
    end
  end

  describe "build_payload/3 booking_page" do
    test "names the page a booking came through, with its full address" do
      profile = build(:profile, username: "joern-22")
      page = build(:booking_page, profile: profile, name: "Einfach ISO", slug: "einfachiso")
      meeting = build(:meeting, booking_page: page)

      payload = PayloadBuilder.build_payload("meeting.created", meeting, "1")

      assert payload.data.meeting.booking_page == %{
               name: "Einfach ISO",
               slug: "einfachiso",
               url: Endpoint.url() <> "/joern-22/einfachiso"
             }
    end

    test "is null for a booking through the host's own page" do
      meeting = build(:meeting, booking_page: nil)
      payload = PayloadBuilder.build_payload("meeting.created", meeting, "1")

      assert Map.fetch!(payload.data.meeting, :booking_page) == nil
    end
  end

  describe "build_payload/3 seat" do
    test "describes the seat of a group meeting the event is about" do
      meeting =
        build(:group_meeting,
          capacity: 6,
          seat: %{participant_id: "seat-1", seats_taken: 3, previous: nil}
        )

      payload = PayloadBuilder.build_payload("meeting.created", meeting, "1")

      assert payload.data.meeting.seat == %{
               id: "seat-1",
               capacity: 6,
               seats_taken: 3,
               previous: nil
             }
    end

    test "names the seat a move replaced" do
      meeting =
        build(:group_meeting,
          capacity: 6,
          seat: %{
            participant_id: "seat-2",
            seats_taken: 1,
            previous: %{
              seat_id: "seat-1",
              meeting_id: "old-meeting",
              start_time: ~U[2026-10-05 14:00:00Z]
            }
          }
        )

      payload = PayloadBuilder.build_payload("meeting.rescheduled", meeting, "1")

      assert payload.data.meeting.seat.previous == %{
               seat_id: "seat-1",
               meeting_id: "old-meeting",
               start_time: "2026-10-05T14:00:00Z"
             }
    end

    test "is absent from a solo booking's payload" do
      payload = PayloadBuilder.build_payload("meeting.created", build(:meeting), "1")

      refute Map.has_key?(payload.data.meeting, :seat)
    end
  end

  describe "build_test_payload/0" do
    test "returns a payload with the webhook.test event type" do
      payload = PayloadBuilder.build_test_payload()

      assert payload.event == "webhook.test"
    end

    test "includes a timestamp in ISO8601 format" do
      payload = PayloadBuilder.build_test_payload()

      assert {:ok, _dt, _offset} = DateTime.from_iso8601(payload.timestamp)
    end

    test "signals this is a test via the data field" do
      payload = PayloadBuilder.build_test_payload()

      assert payload.data.test == true

      assert payload.data.message ==
               "This is a test webhook from Tymeslot. " <>
                 "If you receive this, your webhook is configured correctly!"
    end
  end

  defp answers_for(question, answer) do
    meeting =
      build(:meeting,
        custom_fields_snapshot: [question],
        custom_field_answers: %{question["id"] => answer}
      )

    PayloadBuilder.build_payload("meeting.created", meeting, "1").data.meeting.attendee.custom_field_answers
  end
end
