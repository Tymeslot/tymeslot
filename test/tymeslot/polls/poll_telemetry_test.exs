defmodule Tymeslot.Polls.PollTelemetryTest do
  @moduledoc """
  The life of a meeting poll, reported as telemetry: a draft saved, a poll
  made open to answers, a guest's answers saved and the time confirmed.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :polls

  import Tymeslot.Factory

  alias Ecto.UUID
  alias Tymeslot.Polls
  alias Tymeslot.Polls.Confirm
  alias Tymeslot.Polls.Voting
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.TestMocks

  @activity [:tymeslot, :poll, :activity]

  setup do
    TestMocks.resolve_booking_calendars()
    TelemetryCapture.attach([@activity])

    user = insert(:user)
    insert(:profile, user: user, username: "poll-host-#{user.id}")
    insert(:calendar_integration, user: user, provider: "debug")
    future = DateTime.utc_now() |> DateTime.add(2, :day) |> DateTime.truncate(:second)

    %{user: user, future: future}
  end

  defp attrs(future) do
    %{
      title: "Team sync",
      duration_minutes: 30,
      timezone: "Etc/UTC",
      deadline_at: DateTime.add(future, -1, :hour),
      slots: [%{start_time: future}, %{start_time: DateTime.add(future, 1, :hour)}],
      invitees: [%{email: "ada@example.com", name: "Ada Lovelace"}]
    }
  end

  describe "creating" do
    test "a poll made open straight away is created", %{user: user, future: future} do
      assert {:ok, _poll} = Polls.create_poll(user.id, attrs(future))

      assert_received {@activity, _ref, %{count: 1}, %{stage: :created}}
      refute_received {@activity, _ref, _measurements, _metadata}
    end

    test "a poll with no times is not created", %{user: user, future: future} do
      assert {:error, _reason} = Polls.create_poll(user.id, %{attrs(future) | slots: []})

      refute_received {@activity, _ref, _measurements, _metadata}
    end

    test "a draft is drafted, and created only when published", %{user: user, future: future} do
      assert {:ok, draft} = Polls.create_draft(user.id, attrs(future))

      assert_received {@activity, _ref, %{count: 1}, %{stage: :drafted}}
      refute_received {@activity, _ref, _measurements, _metadata}

      assert {:ok, _poll} = Polls.publish_draft(draft.id, user.id, attrs(future))

      assert_received {@activity, _ref, %{count: 1}, %{stage: :created}}
      refute_received {@activity, _ref, _measurements, _metadata}
    end
  end

  describe "voting" do
    setup do
      poll = insert(:poll)
      slot = insert(:poll_time_slot, poll: poll)
      {:ok, poll} = Polls.get_poll_for_voting(poll.token)
      %{poll: poll, slot: slot}
    end

    test "a guest's saved answers are a vote", %{poll: poll, slot: slot} do
      participant = insert(:poll_participant, poll: poll)

      assert {:ok, _voted} = Voting.cast_votes(poll, participant.token, %{slot.id => "yes"})

      assert_received {@activity, _ref, %{count: 1}, %{stage: :voted}}
      refute_received {@activity, _ref, _measurements, _metadata}
    end

    test "a save with no answers is not", %{poll: poll} do
      participant = insert(:poll_participant, poll: poll)

      assert {:ok, _participant} = Voting.cast_votes(poll, participant.token, %{})

      refute_received {@activity, _ref, _measurements, _metadata}
    end

    test "answers refused are not", %{poll: poll, slot: slot} do
      assert {:error, :unknown_participant} =
               Voting.cast_votes(poll, "no-such-token", %{slot.id => "yes"})

      refute_received {@activity, _ref, _measurements, _metadata}
    end
  end

  describe "confirming" do
    setup %{user: user} do
      poll =
        insert(:poll, user: user, status: :open, timezone: "Europe/Berlin", meeting_type_id: nil)

      start_time = DateTime.utc_now() |> DateTime.add(2, :day) |> DateTime.truncate(:second)

      slot =
        insert(:poll_time_slot,
          poll: poll,
          start_time: start_time,
          end_time: DateTime.add(start_time, 1, :hour)
        )

      guest = insert(:poll_participant, poll: poll, name: "Bob", email: "bob@example.com")
      insert(:poll_vote, participant: guest, time_slot: slot, response: :yes)

      %{poll: poll, slot: slot}
    end

    test "the host's choice of a time is confirmed", %{user: user, poll: poll, slot: slot} do
      assert {:ok, _meeting} = Confirm.confirm(poll.id, slot.id, user.id)

      assert_received {@activity, _ref, %{count: 1}, %{stage: :confirmed}}
      refute_received {@activity, _ref, _measurements, _metadata}
    end

    test "a time that is not the poll's is not", %{user: user, poll: poll} do
      assert {:error, :invalid_slot} = Confirm.confirm(poll.id, UUID.generate(), user.id)

      refute_received {@activity, _ref, _measurements, _metadata}
    end
  end
end
