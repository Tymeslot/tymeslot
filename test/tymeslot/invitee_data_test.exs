defmodule Tymeslot.InviteeDataTest do
  use Tymeslot.DataCase, async: true

  @moduletag :meetings
  @moduletag :integration

  import Tymeslot.Factory
  import Tymeslot.InviteeDataTestHelpers

  alias Tymeslot.Invitations
  alias Tymeslot.Invitations.InvitationSchema
  alias Tymeslot.InviteeData
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.Meetings.GuestSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Polls.PollParticipantSchema
  alias Tymeslot.Polls.PollSchema
  alias Tymeslot.Polls.PollVoteSchema
  alias Tymeslot.Webhooks.WebhookDeliverySchema

  @email "ada@example.com"

  describe "erase/1" do
    setup do
      host = insert(:user)

      booked =
        past_meeting(
          organizer_user: host,
          attendee_name: "Ada Lovelace",
          attendee_email: "Ada@Example.com",
          attendee_phone: "+41 79 000 00 00",
          attendee_message: "See you there",
          location: "Phone call (+41 79 000 00 00)",
          attendee_texts: %{"de" => %{"location" => "Telefonat (+41 79 000 00 00)"}},
          title: "Intro call with Ada Lovelace",
          summary: "Intro call with Ada Lovelace",
          meeting_type: "Intro call",
          custom_field_answers: %{"company_size" => "12"},
          visitor_hash: "abc123",
          cancellation_reason: "Something came up"
        )

      group = insert(:group_meeting, [organizer_user: host, status: :completed] ++ ended(10))

      seat =
        insert(:participant,
          meeting: group,
          email: @email,
          name: "Ada",
          phone: "123",
          visitor_hash: "abc123",
          tracking_params: %{"ref" => "x"}
        )

      other_seat = insert(:participant, meeting: group, email: "bob@example.com", name: "Bob")

      invited = past_meeting(organizer_user: host)
      guest = add_guest(invited, @email)
      guest_of_booker = add_guest(booked, "carol@example.com")

      {poll, slot} = poll_with_slot_ended(10, host)
      voter = insert(:poll_participant, poll: poll, email: @email, name: "Ada")
      vote = insert(:poll_vote, participant: voter, time_slot: slot)

      payment =
        insert(:booking_payment,
          host_user_id: host.id,
          meeting_id: booked.id,
          attendee_email: @email
        )

      delivery = insert(:webhook_delivery, meeting_id: booked.id)

      draft =
        insert(:poll,
          user: host,
          status: :draft,
          draft_invitees: [
            %{email: "Ada@Example.com", name: "Ada"},
            %{email: "bob@example.com", name: "Bob"}
          ]
        )

      %{
        draft: draft,
        booked: booked,
        seat: seat,
        other_seat: other_seat,
        guest: guest,
        guest_of_booker: guest_of_booker,
        voter: voter,
        vote: vote,
        payment: payment,
        delivery: delivery
      }
    end

    test "clears the person's details everywhere they gave them, keeping the rows", ctx do
      assert {:ok, counts} = InviteeData.erase("  ADA@example.com ")

      assert counts == %{
               meetings: 1,
               participants: 1,
               guests: 1,
               poll_participants: 1,
               draft_polls: 1,
               invitations: 0,
               booking_payments: 1,
               seat_holds: 0,
               series: 0,
               deliveries: 1
             }

      meeting = Repo.get!(MeetingSchema, ctx.booked.id)

      assert %{
               attendee_name: nil,
               attendee_email: nil,
               attendee_phone: nil,
               attendee_message: nil,
               location: nil,
               attendee_texts: nil,
               title: "Intro call",
               summary: "Intro call",
               custom_field_answers: %{},
               visitor_hash: nil,
               cancellation_reason: nil,
               status: :completed,
               meeting_type: "Intro call"
             } = meeting

      seat = Repo.get!(ParticipantSchema, ctx.seat.id)
      assert %{name: "", phone: nil, management_token_hash: nil} = seat
      assert %{visitor_hash: nil, tracking_params: tracking_params} = seat
      assert tracking_params == %{}
      assert seat.email == "erased-#{seat.id}@erased.invalid"

      guest = Repo.get!(GuestSchema, ctx.guest.id)
      assert %{name: nil, rsvp_token_hash: nil} = guest
      assert guest.email == "erased-#{guest.id}@erased.invalid"

      voter = Repo.get!(PollParticipantSchema, ctx.voter.id)
      assert %{name: "", token_hash: nil} = voter
      assert Repo.get(PollVoteSchema, ctx.vote.id)

      payment = Repo.get!(BookingPaymentSchema, ctx.payment.id)
      assert %{attendee_email: nil, attendee_name: nil, amount_cents: 5000} = payment

      refute Repo.get(WebhookDeliverySchema, ctx.delivery.id)
    end

    test "leaves other people untouched, including the guests the person invited", ctx do
      assert {:ok, _counts} = InviteeData.erase(@email)

      assert %{name: "Bob", email: "bob@example.com"} =
               Repo.get!(ParticipantSchema, ctx.other_seat.id)

      assert %{email: "carol@example.com"} = Repo.get!(GuestSchema, ctx.guest_of_booker.id)
    end

    test "takes the person off a draft poll's invitees, keeping the others", ctx do
      assert {:ok, _counts} = InviteeData.erase(@email)

      assert PollSchema.draft_invitees(Repo.get!(PollSchema, ctx.draft.id)) == [
               %{email: "bob@example.com", name: "Bob"}
             ]
    end

    test "refuses while the person still has an upcoming booking, and changes nothing", ctx do
      upcoming = insert(:future_meeting, attendee_email: @email)

      assert {:error, {:upcoming_meetings, [uid]}} = InviteeData.erase(@email)
      assert uid == upcoming.uid

      assert %{attendee_name: "Ada Lovelace"} = Repo.get!(MeetingSchema, ctx.booked.id)
      assert %{email: @email} = Repo.get!(PollParticipantSchema, ctx.voter.id)
    end

    test "refuses for an upcoming group seat or guest invitation too" do
      group = insert(:group_meeting, ended(-7))
      insert(:participant, meeting: group, email: "seat@example.com")
      assert {:error, {:upcoming_meetings, [_uid]}} = InviteeData.erase("seat@example.com")

      add_guest(insert(:future_meeting), "guest@example.com")
      assert {:error, {:upcoming_meetings, [_uid]}} = InviteeData.erase("guest@example.com")
    end

    test "erases despite an upcoming booking that was cancelled", ctx do
      insert(:future_meeting, attendee_email: @email, status: :cancelled)

      assert {:ok, %{meetings: 2}} = InviteeData.erase(@email)
      assert %{attendee_email: nil} = Repo.get!(MeetingSchema, ctx.booked.id)
    end

    test "keeps a location that does not carry the attendee's phone" do
      texts = %{"de" => %{"location" => "Raum 4"}}

      meeting =
        past_meeting(
          attendee_email: "dan@example.com",
          location: "Room 4",
          attendee_phone: nil,
          attendee_texts: texts
        )

      assert {:ok, _counts} = InviteeData.erase("dan@example.com")

      assert %{location: "Room 4", attendee_texts: ^texts} =
               Repo.get!(MeetingSchema, meeting.id)
    end

    test "erasing an invitee scrubs their invitations" do
      host = insert(:user)
      {type, invitation} = invite(host, %{name: "Ada Parent", email: "Ada@Example.com"})
      {_type, other} = invite(host, %{name: "Bob Parent", email: "bob@example.com"})
      past_meeting(organizer_user: host, attendee_email: @email, invitation_id: invitation.id)

      assert {:ok, %{invitations: 1}} = InviteeData.erase(@email)

      assert %{name: nil, email: nil, token_hash: token_hash} =
               Repo.get!(InvitationSchema, invitation.id)

      assert token_hash == invitation.token_hash

      assert [%{invitation: %{id: id, email: nil}, status: :used}] =
               Invitations.list(host.id, type)

      assert id == invitation.id

      assert %{name: "Bob Parent", email: "bob@example.com"} =
               Repo.get!(InvitationSchema, other.id)
    end

    test "scrubs an invitation addressed by name only that the person booked through" do
      host = insert(:user)
      {_type, invitation} = invite(host, %{name: "Ada Parent"})
      past_meeting(organizer_user: host, attendee_email: @email, invitation_id: invitation.id)

      assert {:ok, %{invitations: 1}} = InviteeData.erase(@email)
      assert %{name: nil, email: nil} = Repo.get!(InvitationSchema, invitation.id)
    end

    test "scrubs an invitation sent to one address and booked under another" do
      host = insert(:user)
      {_type, invitation} = invite(host, %{name: "Ada Parent", email: "ada.work@example.com"})
      past_meeting(organizer_user: host, attendee_email: @email, invitation_id: invitation.id)

      {_type, untouched} =
        invite(host, %{name: "Bob Parent", email: "bob@example.com"})

      past_meeting(
        organizer_user: host,
        attendee_email: "bob@example.com",
        invitation_id: untouched.id
      )

      assert {:ok, %{invitations: 1}} = InviteeData.erase(@email)
      assert %{name: nil, email: nil} = Repo.get!(InvitationSchema, invitation.id)

      assert %{name: "Bob Parent", email: "bob@example.com"} =
               Repo.get!(InvitationSchema, untouched.id)
    end

    test "rejects a blank or missing email" do
      assert {:error, :invalid_email} = InviteeData.erase("   ")
      assert {:error, :invalid_email} = InviteeData.erase(nil)
    end
  end

  describe "erase_for_host/2" do
    test "erases only what the person gave that host" do
      host = insert(:user)
      other_host = insert(:user)

      mine = past_meeting(organizer_user: host, attendee_email: @email)
      theirs = past_meeting(organizer_user: other_host, attendee_email: @email)
      {their_poll, _slot} = poll_with_slot_ended(10, other_host)
      their_voter = insert(:poll_participant, poll: their_poll, email: @email)

      their_draft =
        insert(:poll, user: other_host, status: :draft, draft_invitees: [%{email: @email}])

      assert {:ok, %{meetings: 1, poll_participants: 0, draft_polls: 0}} =
               InviteeData.erase_for_host(host.id, @email)

      assert %{attendee_email: nil} = Repo.get!(MeetingSchema, mine.id)
      assert %{attendee_email: @email} = Repo.get!(MeetingSchema, theirs.id)
      assert %{email: @email} = Repo.get!(PollParticipantSchema, their_voter.id)

      assert [%{email: @email}] =
               PollSchema.draft_invitees(Repo.get!(PollSchema, their_draft.id))
    end

    test "a host-scoped erasure leaves another host's invitation alone" do
      host = insert(:user)
      other_host = insert(:user)
      {_type, mine} = invite(host, %{name: "Ada Parent", email: @email})
      {_type, theirs} = invite(other_host, %{name: "Ada Parent", email: @email})

      assert {:ok, %{invitations: 1}} = InviteeData.erase_for_host(host.id, @email)

      assert %{name: nil, email: nil} = Repo.get!(InvitationSchema, mine.id)
      assert %{name: "Ada Parent", email: @email} = Repo.get!(InvitationSchema, theirs.id)
    end

    test "is not blocked by the person's upcoming booking with another host" do
      host = insert(:user)
      past_meeting(organizer_user: host, attendee_email: @email)
      insert(:future_meeting, organizer_user: insert(:user), attendee_email: @email)

      assert {:ok, %{meetings: 1}} = InviteeData.erase_for_host(host.id, @email)
    end
  end
end
