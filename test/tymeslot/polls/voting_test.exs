defmodule Tymeslot.Polls.VotingTest do
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :unit
  @moduletag :polls

  import Tymeslot.Factory

  alias Ecto.UUID
  alias Tymeslot.Polls
  alias Tymeslot.Polls.{PollParticipantQueries, PollSchema, Voting}
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Workers.EmailWorker

  describe "get_participant/2" do
    test "returns the poll's participant for their token, with votes loaded" do
      poll = insert(:poll)
      slot = insert(:poll_time_slot, poll: poll)
      participant = insert(:poll_participant, poll: poll)
      insert(:poll_vote, participant: participant, time_slot: slot, response: :yes)

      assert %{id: id, votes: [%{response: :yes}]} =
               Voting.get_participant(poll, participant.token)

      assert id == participant.id
    end

    test "returns nil for a token that belongs to a different poll" do
      poll = insert(:poll)
      insert(:poll_participant, poll: poll)
      other_participant = insert(:poll_participant)

      assert Voting.get_participant(poll, other_participant.token) == nil
    end

    test "returns nil for an unknown token" do
      poll = insert(:poll)

      assert Voting.get_participant(poll, "no-such-token") == nil
    end

    test "returns nil for a token that is not a string" do
      poll = insert(:poll)

      assert Voting.get_participant(poll, nil) == nil
      assert Voting.get_participant(poll, %{"token" => "x"}) == nil
    end
  end

  describe "cast_votes/3" do
    setup do
      poll = insert(:poll)
      start_a = DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.truncate(:second)
      start_b = DateTime.add(start_a, 2, :hour)

      slot_a =
        insert(:poll_time_slot,
          poll: poll,
          start_time: start_a,
          end_time: DateTime.add(start_a, 1, :hour)
        )

      slot_b =
        insert(:poll_time_slot,
          poll: poll,
          start_time: start_b,
          end_time: DateTime.add(start_b, 1, :hour)
        )

      participant = insert(:poll_participant, poll: poll)
      poll = %{poll | time_slots: [slot_a, slot_b]}

      %{poll: poll, slot_a: slot_a, slot_b: slot_b, participant: participant}
    end

    test "persists votes, stamps voted_at, and broadcasts", ctx do
      %{poll: poll, slot_a: slot_a, slot_b: slot_b, participant: participant} = ctx
      Polls.subscribe(poll.id)

      assert {:ok, _participant} =
               Voting.cast_votes(poll, participant.token, %{
                 slot_a.id => "yes",
                 slot_b.id => "if_need_be"
               })

      votes =
        PollParticipantQueries.get_by_poll_and_token(participant.poll_id, participant.token).votes

      assert length(votes) == 2

      responses = Map.new(votes, &{&1.poll_time_slot_id, &1.response})
      assert responses[slot_a.id] == :yes
      assert responses[slot_b.id] == :if_need_be

      assert %DateTime{} =
               PollParticipantQueries.get_by_poll_and_token(
                 participant.poll_id,
                 participant.token
               ).voted_at

      assert_receive {:poll_updated, poll_id}
      assert poll_id == poll.id
    end

    test "replaces an existing vote for the same slot", ctx do
      %{poll: poll, slot_a: slot_a, participant: participant} = ctx

      assert {:ok, _first} = Voting.cast_votes(poll, participant.token, %{slot_a.id => "yes"})

      assert {:ok, _replacement} =
               Voting.cast_votes(poll, participant.token, %{slot_a.id => "no"})

      assert [vote] =
               PollParticipantQueries.get_by_poll_and_token(
                 participant.poll_id,
                 participant.token
               ).votes

      assert vote.poll_time_slot_id == slot_a.id
      assert vote.response == :no
    end

    test "accepts atom responses and the hyphenated if-need-be form", ctx do
      %{poll: poll, slot_a: slot_a, slot_b: slot_b, participant: participant} = ctx

      assert {:ok, _result} =
               Voting.cast_votes(poll, participant.token, %{
                 slot_a.id => :yes,
                 slot_b.id => "if-need-be"
               })

      responses =
        Map.new(
          PollParticipantQueries.get_by_poll_and_token(participant.poll_id, participant.token).votes,
          &{&1.poll_time_slot_id, &1.response}
        )

      assert responses[slot_a.id] == :yes
      assert responses[slot_b.id] == :if_need_be
    end

    test "rejects an unknown slot id and writes nothing", ctx do
      %{poll: poll, participant: participant} = ctx

      assert {:error, :invalid_slot} =
               Voting.cast_votes(poll, participant.token, %{UUID.generate() => "yes"})

      assert PollParticipantQueries.get_by_poll_and_token(participant.poll_id, participant.token).votes ==
               []

      assert PollParticipantQueries.get_by_poll_and_token(participant.poll_id, participant.token).voted_at ==
               nil
    end

    test "rejects an invalid response", ctx do
      %{poll: poll, slot_a: slot_a, participant: participant} = ctx

      assert {:error, :invalid_response} =
               Voting.cast_votes(poll, participant.token, %{slot_a.id => "maybe"})

      assert PollParticipantQueries.get_by_poll_and_token(participant.poll_id, participant.token).votes ==
               []

      assert PollParticipantQueries.get_by_poll_and_token(participant.poll_id, participant.token).voted_at ==
               nil
    end

    test "rejects the whole request when one slot in a multi-slot call is invalid", ctx do
      %{poll: poll, slot_a: slot_a, slot_b: slot_b, participant: participant} = ctx

      assert {:error, :invalid_response} =
               Voting.cast_votes(poll, participant.token, %{
                 slot_a.id => "yes",
                 slot_b.id => "maybe"
               })

      assert PollParticipantQueries.get_by_poll_and_token(participant.poll_id, participant.token).votes ==
               []

      assert PollParticipantQueries.get_by_poll_and_token(participant.poll_id, participant.token).voted_at ==
               nil
    end

    test "rejects an unknown participant token", ctx do
      %{poll: poll} = ctx

      assert {:error, :unknown_participant} =
               Voting.cast_votes(poll, "no-such-token", %{})
    end

    test "rejects a token that belongs to a different poll", ctx do
      %{poll: poll, slot_a: slot_a} = ctx
      other_participant = insert(:poll_participant)

      assert {:error, :unknown_participant} =
               Voting.cast_votes(poll, other_participant.token, %{slot_a.id => "yes"})
    end

    test "the first responses an unconfirmed participant saves confirm them and send one receipt",
         ctx do
      %{poll: poll, slot_a: slot_a} = ctx
      pending = insert(:poll_participant, poll: poll, confirmed_at: nil, link_sent_at: now())

      assert {:ok, confirmed} = Voting.cast_votes(poll, pending.token, %{slot_a.id => "yes"})
      assert %DateTime{} = confirmed.confirmed_at

      {:ok, loaded} = Polls.get_poll_for_voting(poll.token)
      assert pending.id in Enum.map(loaded.participants, & &1.id)
      assert Polls.tallies(loaded)[slot_a.id].yes == 1

      assert {:ok, again} = Voting.cast_votes(poll, pending.token, %{slot_a.id => "no"})
      assert again.confirmed_at == confirmed.confirmed_at

      assert [%{args: %{"participant_id" => id}}] = receipt_jobs()
      assert id == pending.id
    end

    test "saves no votes when the receipt cannot be queued, and saving again sends one", ctx do
      %{poll: poll, slot_a: slot_a, participant: participant} = ctx

      JobRefusal.with_refused_inserts(
        JobRefusal.action("send_poll_vote_receipt"),
        :queue_not_available,
        fn ->
          assert {:error, :not_scheduled} =
                   Voting.cast_votes(poll, participant.token, %{slot_a.id => "yes"})
        end
      )

      assert %{votes: [], voted_at: nil} =
               PollParticipantQueries.get_by_poll_and_token(poll.id, participant.token)

      assert all_enqueued() == []

      assert {:ok, _saved} = Voting.cast_votes(poll, participant.token, %{slot_a.id => "yes"})
      assert [%{args: %{"participant_id" => id}}] = receipt_jobs()
      assert id == participant.id
    end

    test "saves no votes when the host's update cannot be queued, and saving again queues both emails" do
      poll = insert(:poll, notify_on_vote: true)
      slot = insert(:poll_time_slot, poll: poll)
      participant = insert(:poll_participant, poll: poll)
      poll = %{poll | time_slots: [slot]}

      JobRefusal.with_refused_inserts(
        JobRefusal.action("send_poll_vote_digest"),
        :queue_not_available,
        fn ->
          assert {:error, :not_scheduled} =
                   Voting.cast_votes(poll, participant.token, %{slot.id => "yes"})
        end
      )

      assert %{votes: [], voted_at: nil} =
               PollParticipantQueries.get_by_poll_and_token(poll.id, participant.token)

      # The receipt, queued ahead of the update, went with the votes.
      assert all_enqueued() == []

      assert {:ok, _saved} = Voting.cast_votes(poll, participant.token, %{slot.id => "yes"})
      assert [_receipt] = receipt_jobs()

      assert [_digest] =
               all_enqueued(worker: EmailWorker, args: %{"action" => "send_poll_vote_digest"})
    end

    test "keeps the votes when the all-voted nudge cannot be queued", ctx do
      %{poll: poll, slot_a: slot_a, participant: participant} = ctx

      JobRefusal.with_refused_inserts(
        JobRefusal.action("send_poll_host_nudge"),
        :queue_not_available,
        fn ->
          assert {:ok, _saved} =
                   Voting.cast_votes(poll, participant.token, %{slot_a.id => "yes"})
        end
      )

      assert %{votes: [%{response: :yes}], voted_at: %DateTime{}} =
               PollParticipantQueries.get_by_poll_and_token(poll.id, participant.token)

      assert [_receipt] = receipt_jobs()
      assert all_enqueued(worker: EmailWorker, args: %{"action" => "send_poll_host_nudge"}) == []
    end

    test "a participant's first responses send a receipt, later changes do not", ctx do
      %{poll: poll, slot_a: slot_a, participant: participant} = ctx

      assert {:ok, _first} = Voting.cast_votes(poll, participant.token, %{slot_a.id => "yes"})
      assert [_receipt] = receipt_jobs()

      returning =
        insert(:poll_participant, poll: poll, voted_at: DateTime.utc_now(:second))

      assert {:ok, _again} = Voting.cast_votes(poll, returning.token, %{slot_a.id => "no"})
      assert [_still_one] = receipt_jobs()
    end

    test "someone invited without a name gives it with their first responses", ctx do
      %{poll: poll, slot_a: slot_a} = ctx
      invitee = insert(:poll_participant, poll: poll, name: nil, email: "ada@example.com")

      assert {:error, %Ecto.Changeset{}} =
               Voting.cast_votes(poll, invitee.token, %{slot_a.id => "yes"})

      assert {:error, %Ecto.Changeset{}} =
               Voting.cast_votes(poll, invitee.token, %{slot_a.id => "yes"}, name: "  ")

      unsaved = PollParticipantQueries.get_by_poll_and_token(poll.id, invitee.token)
      assert unsaved.votes == [] and unsaved.voted_at == nil and unsaved.name == nil

      assert {:ok, voted} =
               Voting.cast_votes(poll, invitee.token, %{slot_a.id => "yes"}, name: " Ada ")

      assert voted.name == "Ada"
      assert %DateTime{} = voted.voted_at
    end

    test "a name sent with the responses leaves an existing name alone", ctx do
      %{poll: poll, slot_a: slot_a, participant: participant} = ctx

      assert {:ok, voted} =
               Voting.cast_votes(poll, participant.token, %{slot_a.id => "yes"}, name: "Mallory")

      assert voted.name == participant.name
    end

    test "an unconfirmed participant whose link expired cannot vote", ctx do
      %{poll: poll, slot_a: slot_a} = ctx

      expired =
        insert(:poll_participant,
          poll: poll,
          confirmed_at: nil,
          inserted_at: DateTime.add(now(), -49, :hour),
          link_sent_at: DateTime.add(now(), -49, :hour)
        )

      assert {:error, :unknown_participant} =
               Voting.cast_votes(poll, expired.token, %{slot_a.id => "yes"})
    end

    test "confirming is refused once the poll is full, and nothing is written", ctx do
      %{poll: poll, slot_a: slot_a} = ctx
      insert_list(PollSchema.max_participants() - 1, :poll_participant, poll: poll)
      pending = insert(:poll_participant, poll: poll, confirmed_at: nil, link_sent_at: now())

      assert {:error, :poll_full} = Voting.cast_votes(poll, pending.token, %{slot_a.id => "yes"})

      reloaded = PollParticipantQueries.get_by_poll_and_token(poll.id, pending.token)
      assert reloaded.votes == []
      assert reloaded.confirmed_at == nil
      assert receipt_jobs() == []
    end

    test "returns {:error, :voting_closed} on a past-deadline poll", ctx do
      %{slot_a: slot_a, participant: participant} = ctx
      past = DateTime.utc_now() |> DateTime.add(-1, :hour) |> DateTime.truncate(:second)
      closed_poll = insert(:poll, deadline_at: past)
      closed_poll = %{closed_poll | time_slots: [slot_a]}

      assert {:error, :voting_closed} =
               Voting.cast_votes(closed_poll, participant.token, %{slot_a.id => "yes"})
    end

    test "an empty votes map returns the participant without stamping voted_at", ctx do
      %{poll: poll, participant: participant} = ctx

      assert {:ok, returned} = Voting.cast_votes(poll, participant.token, %{})
      assert returned.id == participant.id

      assert PollParticipantQueries.get_by_poll_and_token(participant.poll_id, participant.token).voted_at ==
               nil

      assert PollParticipantQueries.get_by_poll_and_token(participant.poll_id, participant.token).votes ==
               []
    end
  end

  defp now, do: DateTime.utc_now(:second)

  defp receipt_jobs do
    Enum.filter(
      all_enqueued(worker: EmailWorker),
      &(&1.args["action"] == "send_poll_vote_receipt")
    )
  end
end
