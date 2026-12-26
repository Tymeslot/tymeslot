defmodule Tymeslot.Bookings.CreateGroupBookingTest do
  @moduledoc false

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.WorkerTestHelpers, only: [expect_mirotalk_group_success: 0]
  import Tymeslot.Test.ChannelFanoutJobs, only: [run_channel_fanout: 0]

  alias Ecto.Changeset
  alias Tymeslot.Availability.Cache
  alias Tymeslot.Bookings.Create
  alias Tymeslot.EmailServiceMock
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Meetings.SeatBroadcast
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Repo
  alias Tymeslot.Test.EnqueuedJobs
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.TestMocks
  alias Tymeslot.Webhooks
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.VideoRoomWorker
  alias Tymeslot.Workers.WebhookWorker

  # The booking reads the host's calendars before committing; these hosts have
  # nothing in them.
  setup do
    TestMocks.stub_no_calendar_events()
    :ok
  end

  setup :verify_on_exit!

  setup do
    # The booking path asks the calendar module for the meeting type's
    # destination; these tests have no calendar integration, so stub it away.
    stub(Tymeslot.CalendarMock, :get_booking_integration_info, fn _context ->
      {:error, :no_integration}
    end)

    user = insert(:user)
    profile = insert(:profile, user: user)

    # The subject here is group seating, not availability, so the host offers
    # whatever time the fixture picks and the schedule is never the reason a
    # booking is refused.
    _schedule = open_schedule_for(profile)

    meeting_type =
      insert(:meeting_type, user: user, max_participants: 2, allow_guests: true)

    date = Date.add(Date.utc_today(), 5)

    meeting_params = %{
      date: date,
      time: "10:00",
      duration: "30min",
      user_timezone: "Etc/UTC",
      organizer_user_id: user.id,
      meeting_type_id: meeting_type.id
    }

    %{user: user, meeting_type: meeting_type, meeting_params: meeting_params}
  end

  defp form_data(email) do
    %{"name" => "Booker #{email}", "email" => email, "message" => "hello"}
  end

  defp execute(ctx, email, extra_params \\ %{}) do
    Create.execute(
      Map.merge(ctx.meeting_params, extra_params),
      form_data(email)
    )
  end

  test "each seat booked is counted as one group seat, none gated", ctx do
    ref = TelemetryCapture.attach([[:tymeslot, :booking, :created]])

    assert {:ok, _meeting} = execute(ctx, "one@example.com")
    assert {:ok, _meeting} = execute(ctx, "two@example.com")

    for _seat <- 1..2 do
      assert_received {[:tymeslot, :booking, :created], ^ref, %{count: 1},
                       %{kind: :group_seat, gate: :none}}
    end

    refute_received {[:tymeslot, :booking, :created], ^ref, _measurements, _metadata}
  end

  test "a seat refused for want of room is not counted", ctx do
    assert {:ok, _meeting} = execute(ctx, "one@example.com")
    assert {:ok, _meeting} = execute(ctx, "two@example.com")

    ref = TelemetryCapture.attach([[:tymeslot, :booking, :created]])

    assert {:error, :slot_taken} = execute(ctx, "three@example.com")

    refute_received {[:tymeslot, :booking, :created], ^ref, _measurements, _metadata}
  end

  test "first group booking creates the meeting, participant, and a calendar create job",
       ctx do
    assert {:ok, meeting} = execute(ctx, "one@example.com")

    assert meeting.attendee_email == nil
    assert meeting.attendee_name == nil
    assert meeting.title == ctx.meeting_type.name
    assert meeting.status == :confirmed

    assert [participant] = ParticipantQueries.list_live_for_meeting(meeting.id)
    assert participant.email == "one@example.com"
    assert participant.custom_field_answers == %{}

    assert_enqueued(
      worker: CalendarEventWorker,
      args: %{"action" => "create", "meeting_id" => meeting.id}
    )
  end

  test "second booker joins the same meeting and a calendar update job is enqueued", ctx do
    {:ok, meeting} = execute(ctx, "one@example.com")

    assert {:ok, joined} = execute(ctx, "two@example.com")
    assert joined.id == meeting.id
    assert length(ParticipantQueries.list_live_for_meeting(meeting.id)) == 2
    assert length(Repo.all(MeetingSchema)) == 1

    assert_enqueued(
      worker: CalendarEventWorker,
      args: %{"action" => "update", "meeting_id" => meeting.id}
    )
  end

  test "a free booker joining a slot only a payer holds confirms it and schedules its effects",
       ctx do
    start_time = DateTime.new!(ctx.meeting_params.date, ~T[10:00:00], "Etc/UTC")

    held_slot =
      insert(:group_meeting,
        organizer_user: ctx.user,
        meeting_type_ref: ctx.meeting_type,
        start_time: start_time,
        end_time: DateTime.add(start_time, 30, :minute),
        capacity: 2,
        status: :awaiting_payment
      )

    insert(:seat_hold, meeting: held_slot, seats: 1, email: "payer@example.com")

    assert {:ok, meeting} = execute(ctx, "free@example.com")
    assert meeting.id == held_slot.id
    assert Repo.get!(MeetingSchema, held_slot.id).status == :confirmed

    assert_enqueued(
      worker: CalendarEventWorker,
      args: %{"action" => "create", "meeting_id" => meeting.id}
    )

    refute_enqueued(
      worker: CalendarEventWorker,
      args: %{"action" => "update", "meeting_id" => meeting.id}
    )

    assert_enqueued(
      worker: EmailWorker,
      args: %{"action" => "send_reminder_emails", "meeting_id" => meeting.id}
    )
  end

  # The held slot is outside the confirmed-slot unique index until a seat
  # confirms it; the organiser's confirmed one-to-one at the same start
  # collides with it then, and the seat is refused rather than double-booked.
  test "a free booker cannot confirm a held slot the organiser has booked meanwhile", ctx do
    start_time = DateTime.new!(ctx.meeting_params.date, ~T[10:00:00], "Etc/UTC")

    held_slot =
      insert(:group_meeting,
        organizer_user: ctx.user,
        meeting_type_ref: ctx.meeting_type,
        start_time: start_time,
        end_time: DateTime.add(start_time, 30, :minute),
        capacity: 2,
        status: :awaiting_payment
      )

    insert(:seat_hold, meeting: held_slot, seats: 1, email: "payer@example.com")

    insert(:meeting,
      organizer_user: ctx.user,
      start_time: start_time,
      end_time: DateTime.add(start_time, 30, :minute),
      status: :confirmed
    )

    assert {:error, :slot_taken} = execute(ctx, "free@example.com")
    assert Repo.get!(MeetingSchema, held_slot.id).status == :awaiting_payment
    assert ParticipantQueries.list_live_for_meeting(held_slot.id) == []
  end

  test "a full slot surfaces as :slot_taken", ctx do
    {:ok, _meeting} = execute(ctx, "one@example.com")
    {:ok, _joined} = execute(ctx, "two@example.com")

    assert {:error, :slot_taken} = execute(ctx, "three@example.com")
  end

  test "a booker already seated on the slot is told :already_booked", ctx do
    {:ok, meeting} = execute(ctx, "one@example.com")

    assert {:error, :already_booked} = execute(ctx, "ONE@example.com")
    assert length(ParticipantQueries.list_live_for_meeting(meeting.id)) == 1
  end

  test "guests consume seats and are linked to the participant", ctx do
    assert {:ok, meeting} =
             execute(ctx, "host@example.com", %{guest_emails: ["guest@example.com"]})

    assert [participant] = ParticipantQueries.list_live_for_meeting(meeting.id)

    guests = Guests.list_for_meeting(meeting.id)
    assert [%{email: "guest@example.com", participant_id: participant_id}] = guests
    assert participant_id == participant.id

    assert {:error, :slot_taken} = execute(ctx, "late@example.com")
  end

  test "keeps only as many guests as the meeting type lets a booking bring", ctx do
    ctx.meeting_type
    |> Changeset.change(max_participants: 5, max_guests_per_booking: 1)
    |> Repo.update!()

    assert {:ok, meeting} =
             execute(ctx, "host@example.com", %{
               guest_emails: ["one@example.com", "two@example.com", "three@example.com"]
             })

    assert [%{email: "one@example.com"}] = Guests.list_for_meeting(meeting.id)
  end

  test "a committed group booking broadcasts a seat update and invalidates the cache",
       ctx do
    type_id = ctx.meeting_type.id
    :ok = Phoenix.PubSub.subscribe(Tymeslot.PubSub, SeatBroadcast.topic(type_id))

    cache_key =
      Cache.availability_range_key(
        ctx.user.id,
        Date.utc_today(),
        Date.add(Date.utc_today(), 41),
        "Etc/UTC",
        30,
        nil,
        nil
      )

    Cache.put(cache_key, {:ok, %{"seeded" => true}})

    assert {:ok, _meeting} = execute(ctx, "one@example.com")

    assert_receive {:seat_update, ^type_id}
    assert Cache.get_or_compute(cache_key, fn -> :recomputed end) == :recomputed
  end

  describe "video rooms" do
    setup ctx do
      integration = insert(:video_integration, user: ctx.user, provider: "mirotalk")

      {:ok, meeting_type} =
        MeetingTypes.update_meeting_type(ctx.meeting_type, %{
          allow_video: true,
          video_integration_id: integration.id
        })

      %{meeting_type: meeting_type}
    end

    # A group meeting with a video provider used to get no room at all: the
    # group branch ran before the branch that schedules one, so every
    # participant was sent an invite with nowhere to join.
    test "the first seat schedules the room and lets the worker release the emails", ctx do
      assert {:ok, meeting} = execute(ctx, "one@example.com")

      assert_enqueued(
        worker: VideoRoomWorker,
        args: %{"meeting_id" => meeting.id, "announce" => true}
      )

      refute_enqueued(
        worker: EmailWorker,
        args: %{"action" => "send_seat_confirmation_emails", "meeting_id" => meeting.id}
      )
    end

    test "a later seat emails immediately and schedules no second room", ctx do
      {:ok, meeting} = execute(ctx, "one@example.com")

      assert {:ok, %{id: joined_id}} = execute(ctx, "two@example.com")
      assert joined_id == meeting.id

      assert [_only_one] =
               Enum.filter(
                 all_enqueued(worker: VideoRoomWorker),
                 &(&1.args["meeting_id"] == meeting.id)
               )

      assert_enqueued(
        worker: EmailWorker,
        args: %{"action" => "send_seat_confirmation_emails", "meeting_id" => meeting.id}
      )
    end

    # A group meeting type with an auto-creating video provider used to never
    # send the first booker a confirmation: the room worker released a
    # solo-shaped `meeting.created` event against a meeting with no
    # `attendee_*` fields of its own, which the content check of the time
    # then refused as missing fields. Running the real job end to end is the
    # point — a hand-called helper would not have caught that.
    test "the first booker's confirmation reaches them once the room worker runs for real", ctx do
      assert {:ok, meeting} = execute(ctx, "one@example.com")
      assert [participant] = ParticipantQueries.list_live_for_meeting(meeting.id)

      # One join token, the organiser's: the participants share a link that
      # names nobody, which for MiroTalk is the room URL.
      expect_mirotalk_group_success()

      assert :ok =
               perform_job(VideoRoomWorker, %{"meeting_id" => meeting.id, "announce" => true})

      assert_enqueued(
        worker: EmailWorker,
        args: %{
          "action" => "send_seat_confirmation_emails",
          "meeting_id" => meeting.id,
          "participant_id" => participant.id
        }
      )

      expect(EmailServiceMock, :send_seat_update_to_organizer, fn :booked, _email, _details ->
        {:ok, "sent"}
      end)

      # The participant's payload is a `%MeetingSchema{}` overlay, so the
      # location is read from the meeting's own kind: a video meeting is
      # "Video call" to every participant, not the custom fallback.
      expect(EmailServiceMock, :send_appointment_confirmation_to_attendee, fn attendee_email,
                                                                              details ->
        assert attendee_email == "one@example.com"
        assert details.location_type == :video
        {:ok, "sent"}
      end)

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_seat_confirmation_emails",
                 "meeting_id" => meeting.id,
                 "participant_id" => participant.id
               })
    end

    # The seat's own `meeting.created`, raised at booking time by
    # `seat_booked/3`, is the only one: the room job raises none for the slot.
    test "the room worker never re-dispatches meeting.created for a group meeting", ctx do
      {:ok, _webhook} =
        Webhooks.create_webhook(
          ctx.user.id,
          %{
            name: "Bookings",
            url: "https://example.com/hooks/bookings",
            events: ["meeting.created"]
          },
          recent_auth(ctx.user.id)
        )

      assert {:ok, meeting} = execute(ctx, "one@example.com")
      run_channel_fanout()
      assert length(all_enqueued(worker: WebhookWorker)) == 1

      # One join token, the organiser's: the participants share a link that
      # names nobody, which for MiroTalk is the room URL.
      expect_mirotalk_group_success()

      assert :ok =
               perform_job(VideoRoomWorker, %{"meeting_id" => meeting.id, "announce" => true})

      run_channel_fanout()
      assert length(all_enqueued(worker: WebhookWorker)) == 1
    end
  end

  describe "video rooms on providers outside the auto-create allow-list" do
    # Zoom does not auto-create a room (no API-driven creation for it), so the
    # group path fell back to `Policy.auto_creates_video_room?/1`'s allow-list
    # and never scheduled one at all — even though the solo path honours an
    # explicit `:with_video_room` opt for exactly this case.
    test "a Zoom-configured meeting type still gets a room when the caller opts in", ctx do
      integration = insert(:video_integration, user: ctx.user, provider: "zoom")

      {:ok, _meeting_type} =
        MeetingTypes.update_meeting_type(ctx.meeting_type, %{
          allow_video: true,
          video_integration_id: integration.id
        })

      assert {:ok, meeting} =
               Create.execute(ctx.meeting_params, form_data("zoom@example.com"),
                 with_video_room: true
               )

      assert_enqueued(
        worker: VideoRoomWorker,
        args: %{"meeting_id" => meeting.id, "announce" => true}
      )
    end
  end

  test "a failed group booking broadcasts nothing", ctx do
    type_id = ctx.meeting_type.id
    {:ok, _meeting} = execute(ctx, "one@example.com")
    {:ok, _joined} = execute(ctx, "two@example.com")

    :ok = Phoenix.PubSub.subscribe(Tymeslot.PubSub, SeatBroadcast.topic(type_id))
    assert {:error, :slot_taken} = execute(ctx, "three@example.com")

    refute_receive {:seat_update, ^type_id}, 100
  end

  describe "the seat and the jobs it owes commit together" do
    # Stands in for the email scheduler with the seat confirmation's job
    # insert failing; the reminder jobs, scheduled earlier in the same
    # transaction, go through the real scheduler.
    defmodule FailingSeatConfirmations do
      @moduledoc false
      alias Tymeslot.Emails.EmailScheduler

      @spec schedule_seat_confirmation_emails(term(), term()) :: {:error, String.t()}
      def schedule_seat_confirmation_emails(_meeting_id, _participant_id),
        do: {:error, "Failed to schedule job"}

      defdelegate schedule_reminder_emails(meeting_id, value, unit, scheduled_at),
        to: EmailScheduler

      defdelegate cancel_reminder_emails(meeting_id), to: EmailScheduler
    end

    defp fail_seat_confirmations do
      with_scoped_config(:tymeslot, :email_worker_module, FailingSeatConfirmations)
    end

    test "a first seat enqueues its calendar, confirmation and reminder jobs", ctx do
      assert {:ok, meeting} = execute(ctx, "one@example.com")
      assert [participant] = ParticipantQueries.list_live_for_meeting(meeting.id)

      assert_enqueued(
        worker: CalendarEventWorker,
        args: %{"action" => "create", "meeting_id" => meeting.id}
      )

      assert_enqueued(
        worker: EmailWorker,
        args: %{
          "action" => "send_seat_confirmation_emails",
          "meeting_id" => meeting.id,
          "participant_id" => participant.id
        }
      )

      assert_enqueued(
        worker: EmailWorker,
        args: %{"action" => "send_reminder_emails", "meeting_id" => meeting.id}
      )
    end

    test "a first seat whose confirmation cannot be enqueued is rolled back with every job",
         ctx do
      fail_seat_confirmations()

      assert {:error, _reason} = execute(ctx, "one@example.com")

      assert Repo.all(MeetingSchema) == []
      assert Repo.all(ParticipantSchema) == []
      # The calendar and reminder jobs were inserted before the failing one,
      # inside the same transaction, and went with it.
      assert EnqueuedJobs.for_user(ctx.user) == []
    end

    test "a joining seat whose confirmation cannot be enqueued leaves the slot as it was",
         ctx do
      {:ok, meeting} = execute(ctx, "one@example.com")
      jobs_before = all_enqueued()

      fail_seat_confirmations()

      assert {:error, _reason} = execute(ctx, "two@example.com")

      assert [%{email: "one@example.com"}] = ParticipantQueries.list_live_for_meeting(meeting.id)
      assert length(all_enqueued()) == length(jobs_before)

      refute_enqueued(
        worker: CalendarEventWorker,
        args: %{"action" => "update", "meeting_id" => meeting.id}
      )
    end
  end
end
