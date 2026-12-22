defmodule Tymeslot.Emails.EmailScheduler.PollSchedulerLoggingTest do
  # Lowers the global Logger level to read an info line.
  use Tymeslot.DataCase, async: false

  @moduletag :polls
  @moduletag sync: :logger

  alias Ecto.UUID
  alias Tymeslot.Emails.EmailScheduler.PollScheduler
  alias Tymeslot.Test.LogCapture

  setup do
    LogCapture.attach(logger_level: :info, scope: :test)
  end

  test "a scheduled poll email is logged with only the id its job carries" do
    poll_id = UUID.generate()
    participant_id = UUID.generate()

    PollScheduler.schedule_vote_digest(%{id: poll_id})
    %{meta: for_poll} = LogCapture.await_log("Email job scheduled")

    PollScheduler.schedule_vote_receipt(%{id: participant_id})
    %{meta: for_participant} = LogCapture.await_log("Email job scheduled")

    assert %{poll_id: ^poll_id} = for_poll
    refute Map.has_key?(for_poll, :participant_id)

    assert %{participant_id: ^participant_id} = for_participant
    refute Map.has_key?(for_participant, :poll_id)
  end
end
