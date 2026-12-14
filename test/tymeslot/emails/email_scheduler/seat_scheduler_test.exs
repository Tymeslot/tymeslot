defmodule Tymeslot.Emails.EmailScheduler.SeatSchedulerTest do
  use Tymeslot.DataCase, async: true

  @moduletag :emails
  @moduletag :unit

  use Oban.Testing, repo: Tymeslot.Repo

  alias Ecto.UUID
  alias Tymeslot.Emails.EmailScheduler.SeatScheduler
  alias Tymeslot.Workers.EmailWorker

  # The action names are stored in queued jobs, so each scheduler must keep
  # writing the one its handler is registered under. The seat's own
  # cancellation and a participant's copy of the whole meeting's are close
  # names for different emails, and either would still pass validation.
  defp schedules do
    [
      {"send_seat_confirmation_emails", &SeatScheduler.schedule_seat_confirmation_emails(&1, &2)},
      {"send_seat_slot_revived", &SeatScheduler.schedule_seat_slot_revived_email(&1, &2)},
      {"send_seat_email_verification", &SeatScheduler.schedule_seat_verification_email(&1, &2)},
      {"send_seat_cancellation_emails",
       &SeatScheduler.schedule_seat_cancellation_emails(&1, &2, :goes_ahead)},
      {"send_seat_reschedule_emails",
       &SeatScheduler.schedule_seat_reschedule_emails(&1, &2, UUID.generate(), :goes_ahead)},
      {"send_seat_meeting_cancellation",
       &SeatScheduler.schedule_seat_meeting_cancellation_email(&1, &2)},
      {"send_seat_reminder",
       &SeatScheduler.schedule_seat_reminder_email(
         &1,
         &2,
         30,
         "minutes",
         ~U[2030-01-01 09:00:00Z]
       )},
      {"send_seat_session_moved",
       &SeatScheduler.schedule_seat_session_moved(&1, &2, "2030-01-01T09:00:00Z")},
      {"send_seat_reschedule_request",
       &SeatScheduler.schedule_seat_reschedule_request(&1, &2, "2030-01-01T08:00:00Z")}
    ]
  end

  test "each per-seat email is queued under the action its handler is registered for" do
    queued =
      for {action, schedule} <- schedules() do
        meeting_id = UUID.generate()
        participant_id = UUID.generate()

        assert :ok = schedule.(meeting_id, participant_id)

        [job] = all_enqueued(worker: EmailWorker, args: %{"meeting_id" => meeting_id})
        assert job.args["participant_id"] == participant_id

        {action, job.args["action"]}
      end

    assert Enum.reject(queued, fn {expected, actual} -> expected == actual end) == []
  end
end
