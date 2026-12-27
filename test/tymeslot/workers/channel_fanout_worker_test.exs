defmodule Tymeslot.Workers.ChannelFanoutWorkerTest do
  @moduledoc """
  The job that tells the host's webhooks, Telegram chats and Slack channels
  about one booking event: what it schedules, the event as it happened rather
  than the meeting as it is by then, and which failures another run can help
  with.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :notifications
  @moduletag :integration

  import Ecto.Query, only: [where: 3]
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.Test.ChannelFanoutJobs, only: [run_channel_fanout: 0, waiting: 0]

  alias Ecto.Changeset
  alias Oban.Job
  alias Tymeslot.Meetings.SeatView
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Test.ProcessAccessChecker
  alias Tymeslot.Workers.ChannelFanoutWorker
  alias Tymeslot.Workers.SlackWorker
  alias Tymeslot.Workers.TelegramWorker
  alias Tymeslot.Workers.WebhookWorker

  @events ["meeting.created", "meeting.requested", "meeting.rescheduled"]

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      slack_notifications_allowed: true,
      telegram_notifications_allowed: true
    )

    user = insert(:user)

    %{
      user: user,
      webhook: insert(:webhook, user: user, events: @events),
      telegram: insert(:telegram_integration, user: user, events: @events),
      slack: insert(:slack_integration, user: user, events: @events)
    }
  end

  describe "perform/1" do
    test "schedules a delivery for each subscribed webhook, Telegram and Slack integration",
         %{user: user, webhook: webhook, telegram: telegram, slack: slack} do
      meeting = insert(:meeting, organizer_user_id: user.id)
      :ok = ChannelFanoutWorker.enqueue(:meeting_created, meeting)

      assert run_channel_fanout() == [:ok]

      assert [%{args: %{"webhook_id" => webhook_id, "meeting_id" => meeting_id}}] =
               all_enqueued(worker: WebhookWorker)

      assert {webhook_id, meeting_id} == {webhook.id, meeting.id}
      assert [%{args: %{"integration_id" => telegram_id}}] = all_enqueued(worker: TelegramWorker)
      assert telegram_id == telegram.id
      assert [%{args: %{"integration_id" => slack_id}}] = all_enqueued(worker: SlackWorker)
      assert slack_id == slack.id
    end

    test "announces the event as it happened, though the meeting has changed since",
         %{user: user} do
      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          status: :awaiting_approval,
          approval_requested_at: DateTime.utc_now(:second),
          approval_deadline_at: DateTime.add(DateTime.utc_now(:second), 1, :day)
        )

      :ok = ChannelFanoutWorker.enqueue(:meeting_requested, meeting)
      update_row(meeting, status: :confirmed)

      assert run_channel_fanout() == [:ok]

      assert [%{args: %{"event_type" => "meeting.requested", "snapshot" => snapshot}}] =
               all_enqueued(worker: WebhookWorker)

      assert snapshot["status"] == "awaiting_approval"
    end

    test "names who moved the meeting and the start it moved to, though it has moved again",
         %{user: user} do
      meeting = insert(:meeting, organizer_user_id: user.id)
      :ok = ChannelFanoutWorker.enqueue(:meeting_rescheduled, meeting, :host)
      update_row(meeting, start_time: DateTime.add(meeting.start_time, -1, :hour))

      assert run_channel_fanout() == [:ok]

      assert [%{args: %{"acted_by" => "host", "moved_to" => moved_to}}] =
               all_enqueued(worker: SlackWorker)

      assert moved_to == DateTime.to_iso8601(meeting.start_time)
    end

    test "keeps a seat's participant and the seats taken when it was booked", %{user: user} do
      meeting = insert(:group_meeting, organizer_user_id: user.id, capacity: 5)
      seat = insert(:participant, meeting: meeting)
      :ok = ChannelFanoutWorker.enqueue(:meeting_created, SeatView.at_event(meeting, seat))
      insert(:participant, meeting: meeting)

      assert run_channel_fanout() == [:ok]

      assert [%{args: %{"participant_id" => participant_id, "snapshot" => snapshot}}] =
               all_enqueued(worker: WebhookWorker)

      assert participant_id == seat.id
      assert snapshot["seats_taken"] == 1
    end

    test "fails when the host's plan cannot be checked, and a later run delivers",
         %{user: user} do
      meeting = insert(:meeting, organizer_user_id: user.id)
      :ok = ChannelFanoutWorker.enqueue(:meeting_created, meeting)
      assert [job] = waiting()

      with_scoped_config(:tymeslot, :feature_access_checker, ProcessAccessChecker)
      ProcessAccessChecker.answer({:error, :checker_unavailable})

      assert {:error, :feature_access_checker_failed} = ChannelFanoutWorker.perform(job)
      assert deliveries() == []

      ProcessAccessChecker.answer(:ok)

      assert :ok = ChannelFanoutWorker.perform(job)
      assert Enum.sort(deliveries()) == [SlackWorker, TelegramWorker, WebhookWorker]
    end

    test "owes a host without automations access nothing", %{user: user} do
      meeting = insert(:meeting, organizer_user_id: user.id)
      :ok = ChannelFanoutWorker.enqueue(:meeting_created, meeting)

      with_scoped_config(:tymeslot, :feature_access_checker, ProcessAccessChecker)
      ProcessAccessChecker.answer({:error, :insufficient_plan})

      assert run_channel_fanout() == [:ok]
      assert deliveries() == []
    end

    test "fails on a refused delivery, and the same job run again reaches only that channel",
         %{user: user} do
      meeting = insert(:meeting, organizer_user_id: user.id)
      :ok = ChannelFanoutWorker.enqueue(:meeting_created, meeting)
      assert [job] = waiting()

      JobRefusal.refuse_inserts(JobRefusal.worker(SlackWorker))

      assert {:error, {:channels_failed, [:slack]}} = ChannelFanoutWorker.perform(job)
      assert Enum.sort(deliveries()) == [TelegramWorker, WebhookWorker]

      # Waiting deliveries would absorb a repeat of themselves, hiding one.
      Repo.delete_all(where(Job, [j], j.id != ^job.id))
      JobRefusal.refuse_inserts(fn _changeset -> false end)

      assert :ok = ChannelFanoutWorker.perform(job)
      assert deliveries() == [SlackWorker]
    end

    test "discards the event of a meeting that has since been deleted", %{user: user} do
      meeting = insert(:meeting, organizer_user_id: user.id)
      :ok = ChannelFanoutWorker.enqueue(:meeting_created, meeting)
      Repo.delete!(meeting)

      assert [{:discard, reason}] = run_channel_fanout()
      assert ChannelFanoutWorker.expected_outcome?(reason)
      assert deliveries() == []
    end

    test "discards the event of a seat that has since been deleted", %{user: user} do
      meeting = insert(:group_meeting, organizer_user_id: user.id)
      seat = insert(:participant, meeting: meeting)
      :ok = ChannelFanoutWorker.enqueue(:meeting_created, SeatView.at_event(meeting, seat))
      Repo.delete!(seat)

      assert [{:discard, reason}] = run_channel_fanout()
      assert ChannelFanoutWorker.expected_outcome?(reason)
      assert deliveries() == []
    end
  end

  # The worker of every delivery waiting, one entry a job.
  defp deliveries do
    for worker <- [SlackWorker, TelegramWorker, WebhookWorker],
        _job <- all_enqueued(worker: worker),
        do: worker
  end

  defp update_row(row, changes), do: row |> Changeset.change(changes) |> Repo.update!()
end
