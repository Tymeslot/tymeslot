defmodule Tymeslot.Workers.PollInvitationEmailsTest do
  @moduledoc """
  Covers the EmailWorker action that sends a poll invitation: the invitee's
  personal link, the candidate times and the host's note.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :emails

  import Tymeslot.Factory

  alias Tymeslot.Notifications.EmailHandlers
  alias Tymeslot.Workers.EmailWorker

  describe "send_poll_invitation" do
    test "invites the participant with their link, the proposed times and the host's note" do
      user = insert(:user)
      _profile = insert(:profile, user: user, username: "poll-invitation-emails-host")

      poll =
        insert(:poll,
          status: :open,
          user: user,
          title: "Team sync",
          description: "Bring the roadmap.",
          timezone: "Etc/UTC"
        )

      start_time = ~U[2030-03-04 10:00:00Z]

      insert(:poll_time_slot,
        poll: poll,
        start_time: start_time,
        end_time: DateTime.add(start_time, 1, :hour)
      )

      invitee = insert(:poll_participant, poll: poll, name: nil, email: "ada@example.com")

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_poll_invitation",
                 "participant_id" => invitee.id
               })

      assert_receive {:email, email}
      assert email.to == [{"", "ada@example.com"}]
      assert email.subject =~ "Team sync"

      assert email.text_body =~
               "/poll-invitation-emails-host/poll/#{poll.token}?p=#{invitee.token}"

      assert email.text_body =~ "Bring the roadmap."
      assert email.text_body =~ "2030"
    end

    test "is not sent while the host's account is about to be deleted" do
      user = insert(:user, deletion_scheduled_at: DateTime.utc_now(:second))
      _profile = insert(:profile, user: user, username: "poll-invitation-emails-host")
      poll = insert(:poll, status: :open, user: user)
      invitee = insert(:poll_participant, poll: poll, email: "ada@example.com")

      assert {:discard, "host account pending deletion"} =
               perform_job(EmailWorker, %{
                 "action" => "send_poll_invitation",
                 "participant_id" => invitee.id
               })

      refute_receive {:email, _any}, 200
    end
  end

  describe "once voting has closed on a poll the host has still to decide" do
    setup do
      user = insert(:user)
      _profile = insert(:profile, user: user, username: "poll-invitation-emails-host")
      closed_at = DateTime.add(DateTime.utc_now(:second), -1, :hour)
      poll = insert(:poll, status: :open, user: user, deadline_at: closed_at)
      insert(:poll_time_slot, poll: poll, start_time: ~U[2030-03-04 10:00:00Z])

      participant =
        insert(:poll_participant,
          poll: poll,
          email: "ada@example.com",
          voted_at: DateTime.add(closed_at, -1, :hour)
        )

      %{participant: participant}
    end

    for action <- ["send_poll_invitation", "send_poll_participant_link"] do
      test "#{action} asks nobody to vote", %{participant: participant} do
        assert {:discard, reason} =
                 perform_job(EmailWorker, %{
                   "action" => unquote(action),
                   "participant_id" => participant.id
                 })

        assert EmailHandlers.expected_discard?(reason)
        refute_received {:email, _any}
      end
    end

    test "the receipt of a vote cast in time is still sent", %{participant: participant} do
      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_poll_vote_receipt",
                 "participant_id" => participant.id
               })

      assert_received {:email, %{to: [{_name, "ada@example.com"}]}}
    end
  end
end
