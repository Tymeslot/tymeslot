defmodule Tymeslot.Bookings.VerifiedSeatOnPaidSlotIntegrationTest do
  @moduledoc """
  A seat awaiting email verification on a slot a paid seat hold created
  (`:awaiting_payment`): its host made the type free and asked for email
  verification while a booker was still paying. The seat does not count, so
  it holds the slot for verification rather than confirming it; verifying it
  brings the slot to life with its first-seat effects, the hold lapsing
  meanwhile announces nothing, and the seat lapsing while the hold is still
  open hands the slot back to the hold rather than voiding it.

  A slot handed back that way may be one its organiser was told of and then
  told was cancelled (`Tymeslot.Bookings.SeatRelease` held it again when its
  last confirmed seat left). It keeps `email_verified_at`, so the seat that
  confirms it tells the organiser it goes ahead after all, and the hold
  lapsing ends it as the cancelled meeting they were told of.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.Factory
  import Tymeslot.Test.ChannelFanoutJobs, only: [run_channel_fanout: 0]

  @moduletag :bookings
  @moduletag :payments
  @moduletag :integration

  alias Ecto.Changeset
  alias Tymeslot.Bookings.Create
  alias Tymeslot.Bookings.CreateGroup
  alias Tymeslot.Bookings.RescheduleSeat
  alias Tymeslot.Bookings.SeatRelease
  alias Tymeslot.Meetings.EmailVerification
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Meetings.SeatHolds
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.WebhookWorker

  setup :verify_on_exit!

  setup do
    TestMocks.stub_no_calendar_events()

    stub(Tymeslot.CalendarMock, :get_booking_integration_info, fn _context ->
      {:error, :no_integration}
    end)

    %{user: user} = create_always_bookable_profile(timezone: "America/New_York")

    # Free and gated now; the slot below was created while it was paid.
    type =
      insert(:meeting_type,
        user: user,
        duration_minutes: 60,
        max_participants: 3,
        requires_email_verification: true
      )

    insert(:webhook, user: user, events: ["meeting.created", "meeting.cancelled"])

    date = Date.add(Date.utc_today(), 2)

    start_time =
      date |> DateTime.new!(~T[14:00:00], "America/New_York") |> DateTime.shift_zone!("Etc/UTC")

    slot =
      insert(:group_meeting,
        status: :awaiting_payment,
        organizer_user_id: user.id,
        organizer_email: user.email,
        meeting_type_id: type.id,
        start_time: start_time,
        end_time: DateTime.add(start_time, 1, :hour),
        duration: 60,
        capacity: 3,
        video_integration_id: nil,
        reminders: [%{"value" => 1, "unit" => "hours"}]
      )

    hold = insert(:seat_hold, meeting: slot, email: "payer@example.com")

    params = %{
      date: date,
      time: "14:00",
      duration: "60min",
      user_timezone: "America/New_York",
      organizer_user_id: user.id,
      meeting_type_id: type.id
    }

    {:ok, %MeetingSchema{id: slot_id}} =
      Create.execute(params, %{
        "name" => "Gated",
        "email" => "gated@example.com",
        "message" => ""
      })

    seat = Repo.get_by!(ParticipantSchema, meeting_id: slot.id, email: "gated@example.com")

    %{slot: slot, slot_id: slot_id, hold: hold, seat: seat}
  end

  test "the gated seat holds the slot for verification and starts nothing for it", ctx do
    assert ctx.slot_id == ctx.slot.id
    assert ParticipantSchema.unverified?(ctx.seat)

    assert %{status: :awaiting_verification, verification_deadline_at: deadline} =
             reload(ctx.slot)

    assert deadline == ctx.seat.verification_deadline_at

    refute_enqueued(worker: CalendarEventWorker)
    run_channel_fanout()
    refute_enqueued(worker: WebhookWorker)

    assert ["send_seat_email_verification"] = email_actions()
  end

  test "verifying the seat brings the slot to life with its first-seat effects", ctx do
    assert {:ok, :verified, %MeetingSchema{status: :confirmed}} =
             EmailVerification.verify_seat(ctx.seat)

    assert_enqueued(
      worker: CalendarEventWorker,
      args: %{"action" => "create", "meeting_id" => ctx.slot.id}
    )

    assert "send_reminder_emails" in email_actions()
    run_channel_fanout()
    assert_enqueued(worker: WebhookWorker, args: %{"event_type" => "meeting.created"})
  end

  test "the hold lapsing leaves the slot held for the seat, announcing nothing", ctx do
    release_hold(ctx.hold)

    assert reload(ctx.slot).status == :awaiting_verification
    assert email_actions() == ["send_seat_email_verification"]
    refute_enqueued(worker: CalendarEventWorker)
    run_channel_fanout()
    refute_enqueued(worker: WebhookWorker)

    assert {:ok, :verified, %MeetingSchema{status: :confirmed}} =
             EmailVerification.verify_seat(ctx.seat)

    assert_enqueued(
      worker: CalendarEventWorker,
      args: %{"action" => "create", "meeting_id" => ctx.slot.id}
    )
  end

  describe "the seat lapsing while the hold is open" do
    setup ctx do
      assert {:ok, _expired} = EmailVerification.expire_seat(ctx.seat)
      :ok
    end

    test "returns the slot to awaiting payment, still held by the hold", ctx do
      assert %{status: :awaiting_payment, verification_deadline_at: nil, cancelled_at: nil} =
               reload(ctx.slot)

      assert SeatHolds.get(ctx.hold.id).status == :held
    end

    test "lets the hold's payment confirm the slot as its first seat", ctx do
      assert {:ok, {:ok, booking}} =
               Repo.transaction(fn -> CreateGroup.complete_paid_hold(ctx.hold.id) end)

      assert booking.meeting.id == ctx.slot.id
      assert booking.created_meeting?
      assert reload(ctx.slot).status == :confirmed

      assert_enqueued(
        worker: CalendarEventWorker,
        args: %{"action" => "create", "meeting_id" => ctx.slot.id}
      )
    end

    test "expires the slot once the hold lapses too", ctx do
      release_hold(ctx.hold)

      assert reload(ctx.slot).status == :expired
    end
  end

  describe "the seat lapsing on a slot its organiser was told was cancelled" do
    setup ctx do
      told_at = DateTime.add(DateTime.utc_now(:second), -1, :day)
      ctx.slot |> reload() |> Changeset.change(email_verified_at: told_at) |> Repo.update!()

      assert {:ok, _expired} = EmailVerification.expire_seat(ctx.seat)
      assert %{status: :awaiting_payment, email_verified_at: ^told_at} = reload(ctx.slot)

      TestMocks.setup_email_mocks()
      test_pid = self()

      stub(Tymeslot.EmailServiceMock, :send_seat_update_to_organizer, fn kind, _to, _details ->
        send(test_pid, {:organizer, kind})
        {:ok, "sent"}
      end)

      %{emails_before: email_actions()}
    end

    test "the hold's payment tells the organiser it is back on, not newly booked", ctx do
      assert {:ok, {:ok, %{participant: paid_seat}}} =
               Repo.transaction(fn -> CreateGroup.complete_paid_hold(ctx.hold.id) end)

      assert reload(ctx.slot).status == :confirmed
      seat_args = %{"meeting_id" => ctx.slot.id, "participant_id" => paid_seat.id}

      revived_args = Map.put(seat_args, "action", "send_seat_slot_revived")
      assert_enqueued(worker: EmailWorker, args: revived_args)
      assert :ok = perform_job(EmailWorker, revived_args)
      assert_received {:organizer, :revived}

      # The seat's own confirmation reaches its booker and nobody else.
      confirmation_args = Map.put(seat_args, "action", "send_seat_confirmation_emails")
      assert_enqueued(worker: EmailWorker, args: confirmation_args)

      expect(Tymeslot.EmailServiceMock, :send_appointment_confirmation_to_attendee, fn
        "payer@example.com", _details -> {:ok, "sent"}
      end)

      assert :ok = perform_job(EmailWorker, confirmation_args)
      refute_received {:organizer, _kind}
    end

    test "a free seat booked onto it tells the organiser it is back on", ctx do
      # The type asks no verification now, so the free seat counts at once.
      MeetingTypeSchema
      |> Repo.get!(ctx.slot.meeting_type_id)
      |> Changeset.change(requires_email_verification: false)
      |> Repo.update!()

      params = %{
        date: Date.add(Date.utc_today(), 2),
        time: "14:00",
        duration: "60min",
        user_timezone: "America/New_York",
        organizer_user_id: ctx.slot.organizer_user_id,
        meeting_type_id: ctx.slot.meeting_type_id
      }

      assert {:ok, %MeetingSchema{id: slot_id}} =
               Create.execute(params, %{
                 "name" => "Free",
                 "email" => "free@example.com",
                 "message" => ""
               })

      assert slot_id == ctx.slot.id
      assert reload(ctx.slot).status == :confirmed
      assert SeatHolds.get(ctx.hold.id).status == :held

      free_seat =
        Repo.get_by!(ParticipantSchema, meeting_id: ctx.slot.id, email: "free@example.com")

      seat_args = %{"meeting_id" => ctx.slot.id, "participant_id" => free_seat.id}

      revived_args = Map.put(seat_args, "action", "send_seat_slot_revived")
      assert_enqueued(worker: EmailWorker, args: revived_args)
      assert :ok = perform_job(EmailWorker, revived_args)
      assert_received {:organizer, :revived}

      # The seat's own confirmation reaches its booker and nobody else.
      confirmation_args = Map.put(seat_args, "action", "send_seat_confirmation_emails")
      assert_enqueued(worker: EmailWorker, args: confirmation_args)

      expect(Tymeslot.EmailServiceMock, :send_appointment_confirmation_to_attendee, fn
        "free@example.com", _details -> {:ok, "sent"}
      end)

      assert :ok = perform_job(EmailWorker, confirmation_args)
      refute_received {:organizer, _kind}
    end

    test "the hold lapsing ends it cancelled, telling nobody", ctx do
      release_hold(ctx.hold)

      assert %{status: :cancelled, cancelled_at: %DateTime{}} = reload(ctx.slot)
      assert email_actions() == ctx.emails_before
      refute_enqueued(worker: CalendarEventWorker)
      run_channel_fanout()
      refute_enqueued(worker: WebhookWorker)
    end

    test "a guest moving onto it tells the organiser it is back on", ctx do
      stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _from, _to ->
        {:ok, []}
      end)

      other_start = DateTime.add(ctx.slot.start_time, 1, :day)

      other =
        insert(:group_meeting,
          status: :confirmed,
          organizer_user_id: ctx.slot.organizer_user_id,
          organizer_email: ctx.slot.organizer_email,
          meeting_type_id: ctx.slot.meeting_type_id,
          start_time: other_start,
          end_time: DateTime.add(other_start, 1, :hour),
          duration: 60,
          capacity: 3
        )

      mover = insert(:participant, meeting: other, email: "mover@example.com")

      params = %{
        date: Date.to_iso8601(Date.add(Date.utc_today(), 2)),
        time: "14:00",
        duration: "60min",
        user_timezone: "America/New_York"
      }

      assert {:ok, %{meeting: %{id: slot_id}, participant: new_seat}} =
               RescheduleSeat.execute(mover.management_token, params, other.organizer_user_id)

      assert slot_id == ctx.slot.id
      assert reload(ctx.slot).status == :confirmed

      assert_enqueued(
        worker: EmailWorker,
        args: %{
          "action" => "send_seat_slot_revived",
          "meeting_id" => ctx.slot.id,
          "participant_id" => new_seat.id
        }
      )

      # The move's own email still tells the organiser of the move.
      assert_enqueued(
        worker: EmailWorker,
        args: %{"action" => "send_seat_reschedule_emails", "participant_id" => new_seat.id}
      )

      assert %{organizer_notified_at: nil} = Repo.get!(ParticipantSchema, new_seat.id)
    end
  end

  defp release_hold(hold) do
    {:ok, released} =
      Repo.transaction(fn -> elem(SeatRelease.release_hold(hold, :expired), 1) end)

    :ok = SeatRelease.announce_released(released)
  end

  defp email_actions do
    [worker: EmailWorker] |> all_enqueued() |> Enum.map(& &1.args["action"]) |> Enum.sort()
  end

  defp reload(%MeetingSchema{id: id}), do: Repo.get!(MeetingSchema, id)
end
