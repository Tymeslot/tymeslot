defmodule Tymeslot.Emails.EmailScheduler.MeetingSchedulerUniquenessTest do
  @moduledoc """
  An email that waits days for its organiser's own account is not queued a
  second time by a repeated call.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :emails
  @moduletag :bookings

  import Ecto.Query
  import Tymeslot.Factory

  alias Oban.Job
  alias Tymeslot.Emails.EmailScheduler.MeetingScheduler

  @requested_at ~U[2026-12-01 09:00:00Z]

  for {function, args, jobs} <- [
        {:schedule_request_emails, [[relevant_until: @requested_at]], 1},
        {:schedule_request_outcome, [:declined, nil], 1},
        {:schedule_reschedule_request_expired, [], 1},
        # The host's and the attendees'.
        {:schedule_reschedule_request_lapsed, [nil], 2},
        {:schedule_released_guest_cancellations, [], 1},
        {:schedule_reschedule_request, [@requested_at], 1}
      ] do
    test "#{function} queues nothing while the first has waited for two days" do
      meeting = insert(:meeting)
      args = [meeting.id | unquote(Macro.escape(args))]

      assert :ok = apply(MeetingScheduler, unquote(function), args)
      first = jobs(meeting)
      assert length(first) == unquote(jobs)

      two_days_ago = DateTime.add(DateTime.utc_now(), -2, :day)
      Repo.update_all(Job, set: [state: "scheduled", inserted_at: two_days_ago])

      assert :ok = apply(MeetingScheduler, unquote(function), args)
      assert jobs(meeting) == first
    end
  end

  test "another reschedule request is a new email" do
    meeting = insert(:meeting)
    later = DateTime.add(@requested_at, 1, :day)

    assert :ok = MeetingScheduler.schedule_reschedule_request(meeting.id, @requested_at)
    assert :ok = MeetingScheduler.schedule_reschedule_request(meeting.id, later)
    assert length(jobs(meeting)) == 2
  end

  defp jobs(meeting) do
    Repo.all(
      from(j in Job, where: j.args["meeting_id"] == ^meeting.id, order_by: j.id, select: j.id)
    )
  end
end
