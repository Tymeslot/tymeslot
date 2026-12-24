defmodule Tymeslot.Polls.ConfirmGuestRetryTest do
  @moduledoc """
  A confirmed poll invites everybody who answered as a guest, so a mail
  failure partway through them must cost nobody their invitation.
  """
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :polls
  @moduletag :integration

  import Mox
  import Tymeslot.Factory

  alias Tymeslot.EmailServiceMock
  alias Tymeslot.Meetings.GuestQueries
  alias Tymeslot.Polls.Confirm
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!

  test "every participant is invited once, though the provider fails for one at first" do
    TestMocks.resolve_booking_calendars()

    user = insert(:user)
    insert(:profile, user: user)
    poll = insert(:poll, user: user, status: :open, timezone: "Etc/UTC", meeting_type_id: nil)
    start_time = DateTime.add(DateTime.utc_now(:second), 2, :day)

    slot =
      insert(:poll_time_slot,
        poll: poll,
        start_time: start_time,
        end_time: DateTime.add(start_time, 1, :hour)
      )

    for email <- ["ada@example.com", "ben@example.com", "cleo@example.com"] do
      participant = insert(:poll_participant, poll: poll, email: email)
      insert(:poll_vote, participant: participant, time_slot: slot, response: :yes)
    end

    assert {:ok, meeting} = Confirm.confirm(poll.id, slot.id, user.id)

    expect(EmailServiceMock, :send_appointment_confirmation_to_organizer, fn _email, _details ->
      {:ok, "sent"}
    end)

    expect(EmailServiceMock, :send_guest_confirmation, 3, fn
      "ben@example.com", _details -> {:error, :provider_error}
      _email, _details -> {:ok, "sent"}
    end)

    assert {:snooze, _seconds} = run_confirmation(meeting)

    # Only Ben: a second invitation to the others, or a second copy to the
    # host, is a call nothing here expects.
    expect(EmailServiceMock, :send_guest_confirmation, fn "ben@example.com", _details ->
      {:ok, "sent"}
    end)

    assert :ok = run_confirmation(meeting)
    assert GuestQueries.list_unsent_for_meeting(meeting.id) == []
  end

  # The job the confirmation queued, run as Oban would.
  defp run_confirmation(meeting) do
    [job] =
      all_enqueued(
        worker: EmailWorker,
        args: %{"action" => "send_confirmation_emails", "meeting_id" => meeting.id}
      )

    EmailWorker.perform(%{job | attempt: job.attempt + 1})
  end
end
