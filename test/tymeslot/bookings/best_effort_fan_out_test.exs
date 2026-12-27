defmodule Tymeslot.Bookings.BestEffortFanOutTest do
  @moduledoc """
  A booking commits with the job that tells the host's webhooks, Telegram and
  Slack about it (`Tymeslot.Workers.ChannelFanoutWorker`), so a channel that
  fails cannot cost the booking. It fails only that job: the other channels
  are still told, and the job returns an error so that Oban runs it again,
  which tells the channel still owed and nobody a second time. A booking that
  never commits queues none of it.

  Here the Slack step fails two ways: it raises, its read of the host's
  integrations finding the table gone (renamed inside this test's sandbox
  transaction, restored when that rolls back), or its job insert is refused.

  Synchronous: the rename is DDL, and the Slack switch is application config.
  """

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :notifications
  @moduletag :integration
  @moduletag sync: [:app_env, :migrations]

  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.MeetingTestHelpers
  import Tymeslot.Test.ChannelFanoutJobs, only: [run_channel_fanout: 0, waiting: 0]

  alias ErrorTracker.Error
  alias Oban.Job
  alias Tymeslot.Bookings.Activation
  alias Tymeslot.Bookings.Create
  alias Tymeslot.Bookings.CreateAdHoc
  alias Tymeslot.Meetings.Approval
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Polls.Confirm
  alias Tymeslot.Polls.PollSchema
  alias Tymeslot.Repo
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.ChannelFanoutWorker
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.SlackWorker
  alias Tymeslot.Workers.WebhookWorker

  setup do
    previous = Application.get_env(:tymeslot, :slack_notifications_allowed)
    Application.put_env(:tymeslot, :slack_notifications_allowed, true)
    on_exit(fn -> Application.put_env(:tymeslot, :slack_notifications_allowed, previous) end)

    TestMocks.setup_all_mocks()

    %{user: user} = create_always_bookable_profile(timezone: "America/New_York")
    insert(:slack_integration, user: user, events: ["meeting.created", "meeting.requested"])
    insert(:webhook, user: user, events: ["meeting.created", "meeting.requested"])
    meeting_type = insert(:meeting_type, user: user, duration_minutes: 60)

    %{user: user, meeting_type: meeting_type}
  end

  describe "a booking made on the booking page while Slack fails" do
    test "commits when the database fails the Slack read, and a retry tells Slack alone", %{
      user: user,
      meeting_type: meeting_type
    } do
      with_config(:error_tracker, enabled: true)
      hide_slack_integrations!()

      assert {:ok, %MeetingSchema{} = meeting} =
               Create.execute(
                 build_meeting_params(user, %{meeting_type_id: meeting_type.id}),
                 build_form_data()
               )

      assert_booking_stands(meeting)
      assert_retry_tells_only_slack(meeting, &restore_slack_integrations!/0)
      assert reported?("Elixir.Postgrex.Error")
    end

    test "commits when the Slack job is refused, and a retry tells Slack alone", %{
      user: user,
      meeting_type: meeting_type
    } do
      JobRefusal.refuse_inserts(JobRefusal.worker(SlackWorker))

      assert {:ok, %MeetingSchema{} = meeting} =
               Create.execute(
                 build_meeting_params(user, %{meeting_type_id: meeting_type.id}),
                 build_form_data()
               )

      assert_booking_stands(meeting)

      assert_retry_tells_only_slack(meeting, fn ->
        JobRefusal.refuse_inserts(fn _changeset -> false end)
      end)
    end
  end

  describe "a host's own booking from the dashboard" do
    test "commits when the database fails the Slack read, and a retry tells Slack alone",
         %{user: user} do
      hide_slack_integrations!()
      start_time = DateTime.utc_now() |> DateTime.add(2, :day) |> DateTime.truncate(:second)

      assert {:ok, %MeetingSchema{} = meeting} =
               CreateAdHoc.execute(%{
                 title: "Quick sync",
                 start_time: start_time,
                 end_time: DateTime.add(start_time, 1, :hour),
                 attendee_name: "Jane Doe",
                 attendee_email: "jane@example.com",
                 attendee_timezone: "Europe/Berlin",
                 organizer_user_id: user.id,
                 calendar_integration_id: nil,
                 calendar_path: nil,
                 video_integration_id: nil
               })

      assert_booking_stands(meeting)
      assert_retry_tells_only_slack(meeting, &restore_slack_integrations!/0)
    end
  end

  describe "a poll the host confirms" do
    test "is confirmed when the database fails the Slack read, and a retry tells Slack alone",
         %{user: user} do
      %{poll: poll, slot: slot} = open_poll(user)
      hide_slack_integrations!()

      assert {:ok, %MeetingSchema{} = meeting} = Confirm.confirm(poll.id, slot.id, user.id)

      assert_booking_stands(meeting)
      assert Repo.get!(PollSchema, poll.id).status == :confirmed
      assert_retry_tells_only_slack(meeting, &restore_slack_integrations!/0)
    end

    test "sends one Slack notice", %{user: user} do
      %{poll: poll, slot: slot} = open_poll(user)

      assert {:ok, meeting} = Confirm.confirm(poll.id, slot.id, user.id)
      assert run_channel_fanout() == [:ok]

      assert [_one] = deliveries(SlackWorker, meeting)
    end
  end

  describe "a seat on a group meeting" do
    test "is booked when the database fails the Slack read, and a retry tells Slack alone",
         %{user: user} do
      params = group_meeting_params(user)
      hide_slack_integrations!()

      assert {:ok, %MeetingSchema{} = meeting} = Create.execute(params, build_form_data())

      assert [_seat] = ParticipantQueries.list_live_for_meeting(meeting.id)
      assert_retry_tells_only_slack(meeting, &restore_slack_integrations!/0)
    end

    test "sends one Slack notice about each seat's own booker", %{user: user} do
      params = group_meeting_params(user)

      assert {:ok, %{id: meeting_id} = meeting} =
               Create.execute(params, build_form_data(%{"email" => "first@example.com"}))

      assert {:ok, %{id: ^meeting_id}} =
               Create.execute(params, build_form_data(%{"email" => "second@example.com"}))

      assert run_channel_fanout() == [:ok, :ok]

      notified =
        SlackWorker
        |> deliveries(meeting)
        |> Enum.map(& &1.args["participant_id"])
        |> Enum.sort()

      seats =
        meeting_id
        |> ParticipantQueries.list_live_for_meeting()
        |> Enum.map(& &1.id)
        |> Enum.sort()

      assert length(seats) == 2
      assert notified == seats
    end
  end

  describe "the channels are told once, and only of a booking that commits" do
    test "a committed booking sends one Slack notice", %{user: user, meeting_type: meeting_type} do
      assert {:ok, meeting} =
               Create.execute(
                 build_meeting_params(user, %{meeting_type_id: meeting_type.id}),
                 build_form_data()
               )

      assert run_channel_fanout() == [:ok]
      assert [_one] = deliveries(SlackWorker, meeting)
    end

    test "a booking that loses its slot queues none", %{user: user, meeting_type: meeting_type} do
      params = build_meeting_params(user, %{meeting_type_id: meeting_type.id})
      assert {:ok, winner} = Create.execute(params, build_form_data())

      assert {:error, :slot_taken} = Create.execute(params, build_form_data())

      assert run_channel_fanout() == [:ok]
      assert [%{args: %{"meeting_id" => meeting_id}}] = all_enqueued(worker: SlackWorker)
      assert meeting_id == winner.id
    end
  end

  # These paths confirm a booking in a transaction of their own, which queues
  # the announcement with the confirmation.
  describe "paths that confirm a booking" do
    test "approving a request sends one Slack notice", %{user: user} do
      held = held_request(user)

      assert {:ok, _confirmed} = Approval.approve(held)
      assert run_channel_fanout() == [:ok]

      assert [%{args: %{"event_type" => "meeting.created"}}] = deliveries(SlackWorker, held)
    end

    test "an approval stands when the database fails the Slack read, and a retry tells Slack alone",
         %{user: user} do
      held = held_request(user)
      hide_slack_integrations!()

      assert {:ok, %{status: :confirmed}} = Approval.approve(held)

      assert_retry_tells_only_slack(held, &restore_slack_integrations!/0)
    end

    # The payment confirmation does exactly this: it activates in the
    # transaction that confirms the booking
    # (`MeetingPayments.Webhooks.CheckoutCompleted`).
    test "activating in the confirming transaction sends one Slack notice", %{user: user} do
      meeting = insert_meeting_for_user(user, %{status: :confirmed})

      assert {:ok, :ok} =
               Repo.transaction(fn ->
                 Activation.activate_in_transaction(meeting, with_video_room: true)
               end)

      assert run_channel_fanout() == [:ok]
      assert [_one] = deliveries(SlackWorker, meeting)
    end

    test "a confirming transaction that rolls back queues no announcement", %{user: user} do
      meeting = insert_meeting_for_user(user, %{status: :confirmed})

      assert {:error, :lost} =
               Repo.transaction(fn ->
                 :ok = Activation.activate_in_transaction(meeting, with_video_room: true)
                 Repo.rollback(:lost)
               end)

      assert waiting() == []
    end
  end

  # Performs the booking's one fan-out job while Slack fails, heals Slack with
  # `heal` and performs the same job again, as Oban's retry does.
  defp assert_retry_tells_only_slack(meeting, heal) do
    assert [job] = waiting()
    assert {:error, {:channels_failed, [:slack]}} = ChannelFanoutWorker.perform(job)
    assert [_webhook] = deliveries(WebhookWorker, meeting)
    assert deliveries(SlackWorker, meeting) == []

    # A waiting delivery would absorb a repeat of itself, hiding one.
    Repo.delete_all(where(Job, worker: ^inspect(WebhookWorker)))
    heal.()

    assert :ok = ChannelFanoutWorker.perform(job)
    assert [_slack] = deliveries(SlackWorker, meeting)
    assert deliveries(WebhookWorker, meeting) == []
  end

  defp deliveries(worker, meeting),
    do: all_enqueued(worker: worker, args: %{"meeting_id" => meeting.id})

  defp held_request(user) do
    insert_meeting_for_user(user, %{
      status: :awaiting_approval,
      approval_requested_at: DateTime.utc_now(:second),
      approval_deadline_at: DateTime.add(DateTime.utc_now(:second), 1, :day)
    })
  end

  defp hide_slack_integrations!,
    do: Repo.query!("ALTER TABLE slack_integrations RENAME TO slack_integrations_hidden")

  defp restore_slack_integrations!,
    do: Repo.query!("ALTER TABLE slack_integrations_hidden RENAME TO slack_integrations")

  defp open_poll(user) do
    poll = insert(:poll, user: user, status: :open, timezone: "Etc/UTC", meeting_type_id: nil)
    slot_start = DateTime.utc_now() |> DateTime.add(2, :day) |> DateTime.truncate(:second)

    slot =
      insert(:poll_time_slot,
        poll: poll,
        start_time: slot_start,
        end_time: DateTime.add(slot_start, 1, :hour)
      )

    participant = insert(:poll_participant, poll: poll)
    insert(:poll_vote, participant: participant, time_slot: slot, response: :yes)

    %{poll: poll, slot: slot}
  end

  defp group_meeting_params(user) do
    meeting_type = insert(:meeting_type, user: user, max_participants: 2)
    build_meeting_params(user, %{meeting_type_id: meeting_type.id, duration: "30min"})
  end

  defp assert_booking_stands(meeting) do
    assert Repo.get(MeetingSchema, meeting.id)

    assert_enqueued(
      worker: EmailWorker,
      args: %{"action" => "send_confirmation_emails", "meeting_id" => meeting.id}
    )
  end

  defp reported?(kind), do: Repo.exists?(from(e in Error, where: e.kind == ^kind))
end
