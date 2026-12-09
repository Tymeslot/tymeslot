defmodule Tymeslot.InviteeData.RetentionTest do
  use Tymeslot.DataCase, async: true

  @moduletag :meetings
  @moduletag :integration

  import Tymeslot.Factory
  import Tymeslot.InviteeDataTestHelpers
  import Tymeslot.Test.ClockHelpers

  alias Ecto.UUID
  alias Tymeslot.Clock
  alias Tymeslot.Invitations.InvitationSchema
  alias Tymeslot.InviteeData
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.Meetings.GuestSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Polls.PollParticipantSchema
  alias Tymeslot.Polls.PollSchema
  alias Tymeslot.Polls.PollVoteSchema

  @email "ada@example.com"

  # One more than `Tymeslot.InviteeData`'s internal batch size, so a purge has
  # to go round its batching loop a second time to finish.
  @over_one_batch 501

  @frozen_now ~U[2026-06-15 12:00:00Z]
  @window_days 730

  describe "anonymise_expired/1" do
    test "anonymises meetings that ended before the window, with their seats, guests and payments" do
      old =
        past_meeting(
          Keyword.merge(ended(731), attendee_email: "old@example.com", attendee_name: "Old")
        )

      recent = past_meeting(Keyword.merge(ended(700), attendee_email: "recent@example.com"))

      old_guest = add_guest(old, "oldguest@example.com")
      old_group = insert(:group_meeting, ended(800))
      old_seat = insert(:participant, meeting: old_group, email: "oldseat@example.com")
      old_payment = insert(:booking_payment, meeting_id: old.id)

      assert {2, nil} = InviteeData.anonymise_expired(730)

      assert %{attendee_email: nil, attendee_name: nil, invitee_data_erased_at: %DateTime{}} =
               Repo.get!(MeetingSchema, old.id)

      assert %{invitee_data_erased_at: %DateTime{}} = Repo.get!(MeetingSchema, old_group.id)
      assert Repo.get!(GuestSchema, old_guest.id).email =~ "@erased.invalid"
      assert Repo.get!(ParticipantSchema, old_seat.id).email =~ "@erased.invalid"
      assert %{attendee_email: nil} = Repo.get!(BookingPaymentSchema, old_payment.id)

      assert %{attendee_email: "recent@example.com", invitee_data_erased_at: nil} =
               Repo.get!(MeetingSchema, recent.id)
    end

    test "anonymises the participants of polls whose last proposed time ended before the window" do
      host = insert(:user)
      {old_poll, old_slot} = poll_with_slot_ended(731, host)
      old_voter = insert(:poll_participant, poll: old_poll)
      vote = insert(:poll_vote, participant: old_voter, time_slot: old_slot)

      {mixed_poll, _slot} = poll_with_slot_ended(800, host)
      insert(:poll_time_slot, [poll: mixed_poll] ++ ended(10))
      mixed_voter = insert(:poll_participant, poll: mixed_poll)

      assert {1, nil} = InviteeData.anonymise_expired(730)

      assert Repo.get!(PollParticipantSchema, old_voter.id).email =~ "@erased.invalid"
      assert Repo.get(PollVoteSchema, vote.id)
      assert Repo.get!(PollParticipantSchema, mixed_voter.id).email == mixed_voter.email
    end

    test "clears the invitees of drafts last saved before the window" do
      saved = fn days_ago ->
        DateTime.utc_now() |> DateTime.add(-days_ago, :day) |> DateTime.truncate(:second)
      end

      invitees = [%{email: "ada@example.com", name: "Ada"}]
      old = insert(:poll, status: :draft, draft_invitees: invitees, updated_at: saved.(731))
      recent = insert(:poll, status: :draft, draft_invitees: invitees, updated_at: saved.(700))

      assert {1, nil} = InviteeData.anonymise_expired(730)
      assert PollSchema.draft_invitees(Repo.get!(PollSchema, old.id)) == []

      assert [%{email: "ada@example.com"}] =
               PollSchema.draft_invitees(Repo.get!(PollSchema, recent.id))

      assert {0, nil} = InviteeData.anonymise_expired(730)
    end

    test "clears the name and email of invitations last changed before the window" do
      host = insert(:user)
      {_type, old} = invite(host, %{name: "Ada Parent", email: @email})
      last_changed(old, 731)

      assert {1, nil} = InviteeData.anonymise_expired(730)

      assert %{name: nil, email: nil, token_hash: token_hash} =
               Repo.get!(InvitationSchema, old.id)

      assert token_hash == old.token_hash
      assert {0, nil} = InviteeData.anonymise_expired(730)
    end

    test "keeps the name and email of invitations changed inside the window" do
      host = insert(:user)
      {_type, recent} = invite(host, %{name: "Ada Parent", email: @email})
      last_changed(recent, 700)

      assert {0, nil} = InviteeData.anonymise_expired(730)
      assert %{name: "Ada Parent", email: @email} = Repo.get!(InvitationSchema, recent.id)
    end

    test "keeps an old invitation whose meeting ended inside the window" do
      host = insert(:user)
      {_type, invitation} = invite(host, %{name: "Ada Parent", email: @email})
      last_changed(invitation, 731)
      past_meeting(ended(700) ++ [organizer_user: host, invitation_id: invitation.id])

      assert {0, nil} = InviteeData.anonymise_expired(730)
      assert %{name: "Ada Parent", email: @email} = Repo.get!(InvitationSchema, invitation.id)
    end

    test "passes over what it has already anonymised" do
      host = insert(:user)
      past_meeting(ended(731))
      {poll, _slot} = poll_with_slot_ended(731, host)
      insert(:poll_participant, poll: poll)

      assert {2, nil} = InviteeData.anonymise_expired(730)
      assert {0, nil} = InviteeData.anonymise_expired(730)
    end

    test "anonymises nothing for a window that is not a positive number of days" do
      meeting = past_meeting([])

      assert {0, nil} = InviteeData.anonymise_expired(0)
      assert {0, nil} = InviteeData.anonymise_expired(-5)
      assert %{invitee_data_erased_at: nil} = Repo.get!(MeetingSchema, meeting.id)
    end

    test "anonymises and stamps every expired meeting when there is more than one batch" do
      template = build(:meeting, ended(800) ++ [status: :completed])

      ids =
        insert_copies(MeetingSchema, template, @over_one_batch, fn i ->
          %{
            uid: UUID.generate(),
            calendar_uid: UUID.generate(),
            attendee_email: "bulk#{i}@example.com"
          }
        end)

      assert {@over_one_batch, nil} = InviteeData.anonymise_expired(@window_days)

      left_over =
        Repo.all(
          from(m in MeetingSchema,
            where: m.id in ^ids,
            where: not is_nil(m.attendee_email) or is_nil(m.invitee_data_erased_at),
            select: m.id
          )
        )

      assert left_over == []
    end

    test "anonymises every expired poll participant when there is more than one batch" do
      {poll, _slot} = poll_with_slot_ended(800, insert(:user))
      template = build(:poll_participant, poll_id: poll.id, poll: nil, token: nil)

      ids =
        insert_copies(PollParticipantSchema, template, @over_one_batch, fn i ->
          %{email: "voter#{i}@example.com", token_hash: nil}
        end)

      assert {@over_one_batch, nil} = InviteeData.anonymise_expired(@window_days)

      left_over =
        Repo.all(
          from(pp in PollParticipantSchema,
            where: pp.id in ^ids,
            where: not like(pp.email, "%@erased.invalid"),
            select: pp.id
          )
        )

      assert left_over == []
    end

    test "leaves upcoming, in-progress and recently ended meetings untouched" do
      freeze_clock(@frozen_now)

      kept = [cancellation_reason: "Kept", decline_reason: "Kept too"]

      upcoming = meeting_around_now(60, 120, [attendee_email: "upcoming@example.com"] ++ kept)
      in_progress = meeting_around_now(-30, 30, [attendee_email: "now@example.com"] ++ kept)

      just_inside =
        meeting_ending_at(
          DateTime.add(cutoff(), 1, :second),
          [attendee_email: "inside@example.com"] ++ kept
        )

      assert {0, nil} = InviteeData.anonymise_expired(@window_days)

      for meeting <- [upcoming, in_progress, just_inside] do
        assert %{
                 attendee_name: "Test Attendee",
                 attendee_message: "Looking forward to our meeting!",
                 cancellation_reason: "Kept",
                 decline_reason: "Kept too",
                 invitee_data_erased_at: nil
               } = reloaded = Repo.get!(MeetingSchema, meeting.id)

        assert reloaded.attendee_email == meeting.attendee_email
      end
    end

    test "anonymises old meetings whatever their status" do
      freeze_clock(@frozen_now)
      end_time = DateTime.add(cutoff(), -1, :day)

      statuses = [
        :pending,
        :awaiting_approval,
        :confirmed,
        :cancelled,
        :completed,
        :reschedule_requested,
        :awaiting_payment,
        :expired
      ]

      meetings =
        Enum.map(statuses, fn status ->
          meeting_ending_at(end_time, status: status, cancellation_reason: "Something came up")
        end)

      declined =
        meeting_ending_at(end_time,
          status: :cancelled,
          decline_reason: "Fully booked",
          approval_declined_at: end_time
        )

      all = [declined | meetings]
      expected = length(all)

      assert {^expected, nil} = InviteeData.anonymise_expired(@window_days)

      for meeting <- all do
        assert %{
                 attendee_name: nil,
                 attendee_email: nil,
                 attendee_message: nil,
                 cancellation_reason: nil,
                 decline_reason: nil,
                 invitee_data_erased_at: @frozen_now
               } = Repo.get!(MeetingSchema, meeting.id),
               "expected the #{meeting.status} meeting to be anonymised"
      end
    end

    test "anonymises a meeting ending a second before the cutoff, not one ending on it" do
      freeze_clock(@frozen_now)

      on_cutoff = meeting_ending_at(cutoff(), attendee_email: "on@example.com")
      before_cutoff = meeting_ending_at(DateTime.add(cutoff(), -1, :second))

      assert {1, nil} = InviteeData.anonymise_expired(@window_days)

      assert %{attendee_email: "on@example.com", invitee_data_erased_at: nil} =
               Repo.get!(MeetingSchema, on_cutoff.id)

      assert %{attendee_email: nil, invitee_data_erased_at: @frozen_now} =
               Repo.get!(MeetingSchema, before_cutoff.id)
    end

    test "leaves the participants of a poll with no proposed times alone" do
      poll = insert(:poll, user: insert(:user))
      voter = insert(:poll_participant, poll: poll, email: "slotless@example.com")

      assert {0, nil} = InviteeData.anonymise_expired(1)

      assert %{email: "slotless@example.com", name: name} =
               Repo.get!(PollParticipantSchema, voter.id)

      assert name == voter.name
    end
  end

  defp last_changed(invitation, days_ago) do
    at = DateTime.utc_now() |> DateTime.add(-days_ago, :day) |> DateTime.truncate(:second)
    {1, nil} = Repo.update_all(where(InvitationSchema, id: ^invitation.id), set: [updated_at: at])
  end

  defp cutoff, do: DateTime.add(@frozen_now, -@window_days, :day)

  defp meeting_around_now(start_offset_minutes, end_offset_minutes, attrs) do
    now = Clock.utc_now()

    insert(
      :meeting,
      [
        start_time: DateTime.add(now, start_offset_minutes, :minute),
        end_time: DateTime.add(now, end_offset_minutes, :minute),
        status: :confirmed
      ] ++ attrs
    )
  end

  defp meeting_ending_at(end_time, attrs \\ []) do
    insert(
      :meeting,
      [start_time: DateTime.add(end_time, -60, :minute), end_time: end_time, status: :completed] ++
        attrs
    )
  end

  # Bulk-inserts `count` copies of the unsaved `template`, each with the
  # unique columns `vary` returns for its index, and returns their ids.
  defp insert_copies(schema, template, count, vary) do
    now = DateTime.utc_now(:second)
    fields = schema.__schema__(:fields) -- [:id]
    base = template |> Map.take(fields) |> Map.merge(%{inserted_at: now, updated_at: now})

    rows =
      for i <- 1..count do
        base |> Map.merge(vary.(i)) |> Map.put(:id, UUID.generate())
      end

    {^count, _rows} = Repo.insert_all(schema, rows)
    Enum.map(rows, & &1.id)
  end
end
