defmodule Tymeslot.Meetings.ApprovalTelemetryTest do
  @moduledoc """
  The host's answers to booking requests counted as telemetry: approved,
  declined or expired, each once, and never for a request the invitee
  withdrew or an answer that was refused.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  import Mox

  @moduletag :bookings
  @moduletag :meetings

  alias Tymeslot.Meetings.Approval
  alias Tymeslot.Test.TelemetryCapture

  setup :verify_on_exit!

  defp held_meeting(overrides \\ []) do
    user = insert(:user)

    insert(
      :meeting,
      Keyword.merge(
        [
          status: :awaiting_approval,
          organizer_user: user,
          organizer_user_id: user.id,
          approval_requested_at: DateTime.utc_now(:second),
          approval_deadline_at: DateTime.add(DateTime.utc_now(:second), 24, :hour)
        ],
        overrides
      )
    )
  end

  describe "telemetry" do
    setup do
      %{ref: TelemetryCapture.attach([[:tymeslot, :booking, :request_answered]])}
    end

    test "an approval is counted once, and the loser of a second answer is not", %{ref: ref} do
      meeting = held_meeting()

      assert {:ok, _confirmed} = Approval.approve(meeting)
      assert {:error, :not_awaiting_approval} = Approval.approve(meeting)

      assert_received {[:tymeslot, :booking, :request_answered], ^ref, %{count: 1},
                       %{outcome: :approved}}

      refute_received {[:tymeslot, :booking, :request_answered], ^ref, _measurements, _metadata}
    end

    test "a decline is counted without its reason", %{ref: ref} do
      assert {:ok, _declined} = Approval.decline(held_meeting(), "Not this week")

      assert_received {[:tymeslot, :booking, :request_answered], ^ref, %{count: 1}, metadata}
      assert metadata == %{outcome: :declined}
    end

    test "an expiry is counted as expired", %{ref: ref} do
      assert {:ok, %{status: :expired}} = Approval.expire(held_meeting())

      assert_received {[:tymeslot, :booking, :request_answered], ^ref, %{count: 1},
                       %{outcome: :expired}}
    end

    test "an answer given after the deadline is counted as expired, not approved", %{ref: ref} do
      meeting =
        held_meeting(approval_deadline_at: DateTime.add(DateTime.utc_now(:second), -60))

      assert {:error, :not_awaiting_approval} = Approval.approve(meeting)

      assert_received {[:tymeslot, :booking, :request_answered], ^ref, %{count: 1},
                       %{outcome: :expired}}

      refute_received {[:tymeslot, :booking, :request_answered], ^ref, _measurements, _metadata}
    end

    test "a request the invitee withdraws is not an answer, but is counted as withdrawn once",
         %{ref: ref} do
      withdrawn_ref = TelemetryCapture.attach([[:tymeslot, :booking, :request_withdrawn]])
      meeting = held_meeting()

      assert {:ok, _withdrawn} = Approval.withdraw(meeting)
      assert {:error, :not_awaiting_approval} = Approval.withdraw(meeting)

      refute_received {[:tymeslot, :booking, :request_answered], ^ref, _measurements, _metadata}

      assert_received {[:tymeslot, :booking, :request_withdrawn], ^withdrawn_ref, %{count: 1},
                       %{by: :attendee}}

      refute_received {[:tymeslot, :booking, :request_withdrawn], ^withdrawn_ref, _, _}
    end

    test "a request whose tentative event the host deleted is withdrawn by the calendar" do
      ref = TelemetryCapture.attach([[:tymeslot, :booking, :request_withdrawn]])

      assert {:ok, _withdrawn} = Approval.withdraw(held_meeting(), withdrawn_by: :calendar)

      assert_received {[:tymeslot, :booking, :request_withdrawn], ^ref, %{count: 1},
                       %{by: :calendar}}
    end

    test "an approval that is refused counts nothing", %{ref: ref} do
      started = held_meeting(start_time: DateTime.add(DateTime.utc_now(:second), -60))

      assert {:error, :meeting_started} = Approval.approve(started)

      refute_received {[:tymeslot, :booking, :request_answered], ^ref, _measurements, _metadata}
    end
  end
end
