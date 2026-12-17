defmodule Tymeslot.Bookings.OrchestratorCompositionTest do
  @moduledoc """
  Composition tests for `Tymeslot.Bookings.Orchestrator`.

  `orchestrator_idor_test.exs` already locks in the organiser-scoping
  contract on the reschedule path; this module covers the remaining
  wrapper behaviour:

    * happy-path `submit_booking/2` delegates to `Create.execute/2` and
      yields a persisted meeting,
    * the rescheduling branch (`is_rescheduling: true`) delegates to
      `Reschedule.execute/4` and enqueues the expected CalendarEvent /
      webhook / Telegram jobs,
    * `get_meeting_for_reschedule/2` rejects meetings that policy
      disallows even for the correct organiser.

  Taken together with `confirmation_emails_integration_test.exs` (which
  covers `Create.execute/2` end-to-end), the wrapper is no longer a
  coverage blind spot.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :integration

  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Ecto.UUID
  alias Tymeslot.Bookings.Orchestrator
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.VideoRoomWorker

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      telegram_notifications_allowed: true,
      telegram_shared_bot: false
    )

    TestMocks.setup_calendar_mocks()
    TestMocks.setup_email_mocks()

    Mox.stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end ->
      {:ok, []}
    end)

    user =
      insert(:user, email: "organiser-orchestrator-composition@example.com", name: "Organiser")

    profile = insert(:profile, user: user, timezone: "Europe/Berlin")
    # Booking composition is the subject here, so the host offers every hour
    # of every day and the schedule never refuses the bookings these tests make.
    schedule = open_schedule_for(profile)

    meeting_type =
      insert(:meeting_type, user: user, name: "Intro", duration_minutes: 30, is_active: true)

    %{user: user, profile: profile, schedule: schedule, meeting_type: meeting_type}
  end

  describe "submit_booking/2 — new booking" do
    test "destructures the wrapper params and persists a confirmed meeting", %{
      user: user,
      meeting_type: meeting_type
    } do
      params = %{
        form_data: %{
          "name" => "Attendee",
          "email" => "attendee@example.com",
          "message" => ""
        },
        meeting_params: %{
          date: Date.add(Date.utc_today(), 1),
          time: "14:00",
          duration: "30min",
          user_timezone: "Europe/Berlin",
          organizer_user_id: user.id,
          meeting_type_id: meeting_type.id
        }
      }

      assert {:ok, meeting} = Orchestrator.submit_booking(params)
      assert meeting.status == :confirmed
      assert meeting.attendee_email == "attendee@example.com"

      assert_enqueued(
        worker: EmailWorker,
        args: %{"action" => "send_confirmation_emails", "meeting_id" => meeting.id}
      )
    end
  end

  describe "submit_booking/2 — a refused booking time" do
    test "passes the refusal through as the booking rules gave it", %{
      user: user,
      schedule: schedule,
      meeting_type: meeting_type
    } do
      Repo.update!(Changeset.change(schedule, advance_booking_days: 30))

      params = %{
        form_data: %{"name" => "Attendee", "email" => "attendee@example.com", "message" => ""},
        meeting_params: %{
          date: Date.add(Date.utc_today(), 800),
          time: "14:00",
          duration: "30min",
          user_timezone: "Europe/Berlin",
          organizer_user_id: user.id,
          meeting_type_id: meeting_type.id
        }
      }

      assert {:error, {:too_far_ahead, 30}} = Orchestrator.submit_booking(params)
      assert Repo.aggregate(MeetingSchema, :count) == 0
    end
  end

  describe "submit_booking/2 — new booking with video room" do
    test "routes through the video-room branch and enqueues VideoRoomWorker", %{user: user} do
      video_integration = insert(:video_integration, user: user, provider: "mirotalk")

      # The chosen location is what decides a room gets created, so the type
      # has to offer one; `meeting_type` from setup is in-person only.
      video_type =
        insert(:meeting_type,
          user: user,
          name: "Video Call",
          locations: [video_location(video_integration)]
        )

      params = %{
        form_data: %{
          "name" => "Attendee",
          "email" => "attendee@example.com",
          "message" => ""
        },
        meeting_params: %{
          date: Date.add(Date.utc_today(), 1),
          time: "15:00",
          duration: "30min",
          user_timezone: "Europe/Berlin",
          organizer_user_id: user.id,
          meeting_type_id: video_type.id,
          with_video_room: true
        }
      }

      assert {:ok, meeting} = Orchestrator.submit_booking(params)
      assert meeting.status == :confirmed

      assert_enqueued(
        worker: VideoRoomWorker,
        args: %{"meeting_id" => meeting.id, "announce" => true}
      )
    end
  end

  # The booking page always submits with `with_video_room: true`, so these go
  # through the exact path a visitor's submit takes.
  describe "submit_booking/2 — the fresh calendar read" do
    test "one submit reads the host's calendars exactly once", %{
      user: user,
      meeting_type: meeting_type
    } do
      count_fresh_fetches(fn -> {:ok, []} end)

      assert {:ok, %{status: :confirmed}} =
               Orchestrator.submit_booking(video_submit(user, meeting_type))

      assert_received {:fresh_fetch, _user_id}
      refute_received {:fresh_fetch, _user_id}
    end

    test "an inactive meeting type is refused without reading the calendars", %{user: user} do
      inactive = insert(:meeting_type, user: user, duration_minutes: 30, is_active: false)

      count_fresh_fetches(fn -> {:ok, []} end)

      assert {:error, :meeting_type_inactive} =
               Orchestrator.submit_booking(video_submit(user, inactive))

      refute_received {:fresh_fetch, _user_id}
    end

    @tag :capture_log
    test "a calendar adapter that raises refuses the booking instead of crashing the caller",
         %{user: user, meeting_type: meeting_type} do
      count_fresh_fetches(fn -> raise "provider adapter blew up" end)

      # Unverifiable, not taken: the booker is told to try again later.
      assert {:error, :availability_unverifiable} =
               Orchestrator.submit_booking(video_submit(user, meeting_type))

      assert_received {:fresh_fetch, _user_id}
      assert Repo.aggregate(MeetingSchema, :count) == 0
    end
  end

  describe "submit_booking/2 — reschedule" do
    test "delegates to the reschedule path when is_rescheduling: true", %{
      user: user,
      meeting_type: meeting_type
    } do
      original = insert_future_meeting(user, meeting_type)

      # This profile has no explicit schedule, so `Bookings.ScheduleCheck` falls
      # back to the hard-coded business hours (11:00-19:30, Mon-Fri); the target
      # must be a weekday and land inside that window.
      target_date = next_bookable_weekday(5)

      params = %{
        form_data: %{},
        meeting_params: %{
          date: Date.to_iso8601(target_date),
          time: "14:00",
          duration: "30min",
          user_timezone: "Europe/Berlin"
        }
      }

      assert {:ok, updated} =
               Orchestrator.submit_booking(params,
                 is_rescheduling: true,
                 reschedule_uid: original.uid,
                 organizer_user_id: user.id
               )

      assert updated.id == original.id

      assert [job] = all_enqueued(worker: CalendarEventWorker)
      assert job.args["action"] == "update"
      assert job.args["meeting_id"] == original.id
    end

    test "returns a descriptive error when the reschedule uid does not exist", %{user: user} do
      # The domain layer surfaces the semantic :meeting_not_found atom — the
      # web layer, not the domain layer, renders it to display text.
      assert {:error, :meeting_not_found} =
               Orchestrator.submit_booking(
                 %{form_data: %{}, meeting_params: %{}},
                 is_rescheduling: true,
                 reschedule_uid: "nope",
                 organizer_user_id: user.id
               )
    end
  end

  describe "submit_booking/2 — telemetry" do
    setup do
      ref =
        TelemetryCapture.attach([
          [:tymeslot, :booking, :submit, :stop],
          [:tymeslot, :booking, :submit, :exception],
          [:tymeslot, :booking, :created]
        ])

      %{ref: ref}
    end

    defp assert_submitted(ref, expected) do
      assert_received {[:tymeslot, :booking, :submit, :stop], ^ref, %{duration: duration},
                       metadata}

      assert is_integer(duration)
      assert Map.delete(metadata, :telemetry_span_context) == expected
    end

    test "a confirmed booking is a confirmed submission, counted as created", %{
      user: user,
      meeting_type: meeting_type,
      ref: ref
    } do
      assert {:ok, %{status: :confirmed}} =
               Orchestrator.submit_booking(video_submit(user, meeting_type))

      assert_submitted(ref, %{submission: :new, outcome: :confirmed, reason: :none})

      assert_received {[:tymeslot, :booking, :created], ^ref, %{count: 1},
                       %{kind: :one_to_one, gate: :none}}
    end

    test "a booking held for the host's approval awaits it", %{user: user, ref: ref} do
      type = insert(:meeting_type, user: user, duration_minutes: 30, requires_approval: true)

      assert {:ok, %{status: :awaiting_approval}} =
               Orchestrator.submit_booking(video_submit(user, type))

      assert_submitted(ref, %{submission: :new, outcome: :awaiting_approval, reason: :none})

      assert_received {[:tymeslot, :booking, :created], ^ref, %{count: 1},
                       %{kind: :one_to_one, gate: :approval}}
    end

    test "a booking held for the booker's email awaits it and is not yet created", %{
      user: user,
      ref: ref
    } do
      type =
        insert(:meeting_type, user: user, duration_minutes: 30, requires_email_verification: true)

      assert {:ok, %{status: :awaiting_verification}} =
               Orchestrator.submit_booking(video_submit(user, type))

      assert_submitted(ref, %{submission: :new, outcome: :awaiting_verification, reason: :none})
      refute_received {[:tymeslot, :booking, :created], ^ref, _measurements, _metadata}
    end

    test "an inactive meeting type is a refused submission", %{user: user, ref: ref} do
      inactive = insert(:meeting_type, user: user, duration_minutes: 30, is_active: false)

      assert {:error, :meeting_type_inactive} =
               Orchestrator.submit_booking(video_submit(user, inactive))

      assert_submitted(ref, %{submission: :new, outcome: :refused, reason: :meeting_type_inactive})

      refute_received {[:tymeslot, :booking, :created], ^ref, _measurements, _metadata}
    end

    test "a refusal that carries a number is tagged by its name alone", %{
      user: user,
      schedule: schedule,
      meeting_type: meeting_type,
      ref: ref
    } do
      Repo.update!(Changeset.change(schedule, advance_booking_days: 30))

      submit = video_submit(user, meeting_type)

      submit =
        put_in(submit.meeting_params.date, Date.add(Date.utc_today(), 800))

      assert {:error, {:too_far_ahead, 30}} = Orchestrator.submit_booking(submit)

      assert_submitted(ref, %{submission: :new, outcome: :refused, reason: :too_far_ahead})
    end

    @tag :capture_log
    test "an availability read that fails is a failed submission", %{
      user: user,
      meeting_type: meeting_type,
      ref: ref
    } do
      count_fresh_fetches(fn -> raise "provider adapter blew up" end)

      assert {:error, :availability_unverifiable} =
               Orchestrator.submit_booking(video_submit(user, meeting_type))

      assert_submitted(ref, %{
        submission: :new,
        outcome: :failed,
        reason: :availability_unverifiable
      })
    end

    test "a reschedule is its own kind and creates nothing", %{
      user: user,
      meeting_type: meeting_type,
      ref: ref
    } do
      original = insert_future_meeting(user, meeting_type)

      params = %{
        form_data: %{},
        meeting_params: %{
          date: Date.to_iso8601(next_bookable_weekday(5)),
          time: "14:00",
          duration: "30min",
          user_timezone: "Europe/Berlin"
        }
      }

      assert {:ok, _updated} =
               Orchestrator.submit_booking(params,
                 is_rescheduling: true,
                 reschedule_uid: original.uid,
                 organizer_user_id: user.id
               )

      assert_submitted(ref, %{submission: :reschedule, outcome: :confirmed, reason: :none})
      refute_received {[:tymeslot, :booking, :created], ^ref, _measurements, _metadata}
    end

    test "a reschedule of a meeting that does not exist is a refused reschedule", %{
      user: user,
      ref: ref
    } do
      assert {:error, :meeting_not_found} =
               Orchestrator.submit_booking(%{form_data: %{}, meeting_params: %{}},
                 is_rescheduling: true,
                 reschedule_uid: "nope",
                 organizer_user_id: user.id
               )

      assert_submitted(ref, %{
        submission: :reschedule,
        outcome: :refused,
        reason: :meeting_not_found
      })
    end

    test "a reschedule to a date that does not exist is a refused reschedule", %{
      user: user,
      meeting_type: meeting_type,
      ref: ref
    } do
      original = insert_future_meeting(user, meeting_type)

      params = %{
        form_data: %{},
        meeting_params: %{
          date: "2027-02-30",
          time: "14:00",
          duration: "30min",
          user_timezone: "Europe/Berlin"
        }
      }

      assert {:error, :invalid_datetime} =
               Orchestrator.submit_booking(params,
                 is_rescheduling: true,
                 reschedule_uid: original.uid,
                 organizer_user_id: user.id
               )

      assert_submitted(ref, %{
        submission: :reschedule,
        outcome: :refused,
        reason: :invalid_datetime
      })
    end

    # The span reports an exception with its own `kind` (`:error`, `:exit` or
    # `:throw`), so what was submitted is still told apart beside it.
    test "an exception in a submission reaches the caller, still tagged with what was submitted",
         %{user: user, meeting_type: meeting_type, ref: ref} do
      original = insert_future_meeting(user, meeting_type)

      # A reschedule naming no new time cannot read one.
      assert_raise KeyError, fn ->
        Orchestrator.submit_booking(%{form_data: %{}, meeting_params: %{}},
          is_rescheduling: true,
          reschedule_uid: original.uid,
          organizer_user_id: user.id
        )
      end

      assert_received {[:tymeslot, :booking, :submit, :exception], ^ref, %{duration: _duration},
                       %{submission: :reschedule, kind: :error, reason: {:badkey, :date, _params}}}

      refute_received {[:tymeslot, :booking, :submit, :stop], ^ref, _measurements, _metadata}
    end

    test "a seat token takes the submission as a reschedule, whatever else is set", %{
      user: user,
      meeting_type: meeting_type,
      ref: ref
    } do
      assert {:error, _reason} =
               Orchestrator.submit_booking(video_submit(user, meeting_type),
                 reschedule_seat_token: "not-a-token",
                 organizer_user_id: user.id
               )

      assert_received {[:tymeslot, :booking, :submit, :stop], ^ref, _measurements, metadata}
      assert %{submission: :reschedule, outcome: :refused} = metadata
    end
  end

  describe "get_meeting_for_reschedule/2" do
    test "returns the meeting when the organiser matches and policy allows it", %{user: user} do
      meeting = insert_future_meeting(user, nil)

      assert {:ok, fetched} = Orchestrator.get_meeting_for_reschedule(meeting.uid, user.id)
      assert fetched.id == meeting.id
    end

    test "returns an error when policy blocks the reschedule", %{user: user} do
      # A cancelled meeting fails `Policy.can_reschedule_meeting?/1`
      # regardless of organiser identity.
      meeting =
        insert(:meeting,
          uid: UUID.generate(),
          organizer_user_id: user.id,
          organizer_email: "organiser-orchestrator-composition@example.com",
          status: :cancelled,
          start_time: future_datetime(3, :day),
          end_time: DateTime.add(future_datetime(3, :day), 30, :minute)
        )

      assert {:error, {:not_reschedulable, :cancelled}} =
               Orchestrator.get_meeting_for_reschedule(meeting.uid, user.id)
    end

    # The page that pre-fills the reschedule form and draws its grid applies
    # the same rule the submit does, so it does not offer to move a booking
    # the submit would then refuse.
    test "refuses an expired booking, as the reschedule submit does", %{user: user} do
      meeting = insert_future_meeting(user, nil)
      # A lapsed approval request: `Approval` stamps the resolution.
      {:ok, expired} =
        MeetingQueries.update_meeting(meeting, %{
          status: :expired,
          approval_resolved_at: DateTime.utc_now(:second)
        })

      assert {:error, {:not_reschedulable, :expired}} =
               Orchestrator.get_meeting_for_reschedule(expired.uid, user.id)
    end
  end

  # ----- helpers -----

  defp insert_future_meeting(user, nil) do
    start_time = future_datetime(3, :day)

    insert(:meeting,
      uid: UUID.generate(),
      organizer_user_id: user.id,
      organizer_email: "organiser-orchestrator-composition@example.com",
      start_time: start_time,
      end_time: DateTime.add(start_time, 30, :minute),
      duration: 30,
      status: :confirmed
    )
  end

  defp insert_future_meeting(user, meeting_type) do
    start_time = future_datetime(3, :day)

    insert(:meeting,
      uid: UUID.generate(),
      organizer_user_id: user.id,
      organizer_email: "organiser-orchestrator-composition@example.com",
      meeting_type_id: meeting_type.id,
      start_time: start_time,
      end_time: DateTime.add(start_time, 30, :minute),
      duration: 30,
      status: :confirmed
    )
  end

  # Reports every fresh calendar read to the test process; the read runs in a
  # task, so it is counted by message rather than by Mox's call count.
  defp count_fresh_fetches(response) do
    test_pid = self()

    Mox.stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn user_id, _start, _end ->
      send(test_pid, {:fresh_fetch, user_id})
      response.()
    end)
  end

  defp video_submit(user, meeting_type) do
    %{
      form_data: %{"name" => "Attendee", "email" => "attendee@example.com", "message" => ""},
      meeting_params: %{
        date: Date.add(Date.utc_today(), 1),
        time: "11:00",
        duration: "30min",
        user_timezone: "Europe/Berlin",
        organizer_user_id: user.id,
        meeting_type_id: meeting_type.id,
        with_video_room: true
      }
    }
  end

  defp future_datetime(amount, unit) do
    DateTime.utc_now() |> DateTime.add(amount, unit) |> DateTime.truncate(:second)
  end
end
