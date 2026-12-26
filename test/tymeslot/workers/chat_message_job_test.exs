defmodule Tymeslot.Workers.ChatMessageJobTest do
  @moduledoc """
  A Slack or Telegram message that waited out an outage: it is not lost, it
  does not count against the integration, and it is dropped when the meeting
  has moved on meanwhile.
  """
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :automation
  @moduletag :workers
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.Test.ChannelFanoutJobs, only: [run_channel_fanout: 0]

  alias Ecto.Changeset
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.Meetings.SeatView
  alias Tymeslot.Notifications.ChannelFanout
  alias Tymeslot.Notifications.Events
  alias Tymeslot.Slack.SlackIntegrationSchema
  alias Tymeslot.Telegram.TelegramIntegrationSchema
  alias Tymeslot.Workers.SlackWorker
  alias Tymeslot.Workers.TelegramWorker

  @overtaken {:discard, "Overtaken by a later change"}

  @events [
    "meeting.created",
    "meeting.series_created",
    "meeting.requested",
    "meeting.series_requested",
    "meeting.cancelled",
    "meeting.rescheduled"
  ]

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      slack_notifications_allowed: true,
      telegram_notifications_allowed: true
    )

    host = insert(:user)

    %{
      host: host,
      slack: insert(:slack_integration, user: host, events: @events),
      telegram: insert(:telegram_integration, user: host, events: @events)
    }
  end

  describe "a five-minute outage" do
    test "loses no message of a cancelled ten-seat session and leaves both integrations on",
         %{host: host, slack: slack, telegram: telegram} do
      session =
        insert(:group_meeting,
          organizer_user: host,
          organizer_email: host.email,
          capacity: 10
        )

      names = for letter <- ?A..?J, do: "Seat #{<<letter>>}"
      for name <- names, do: insert(:participant, meeting: session, name: name)

      assert {:ok, _cancelled} = Cancel.execute(session, caller: :organizer)

      run_channel_fanout()
      jobs = chat_jobs()
      assert length(jobs) == 20

      test_pid = self()

      stub(Tymeslot.HTTPClientMock, :post, fn _url, body, _headers, _opts ->
        if Process.get(:elapsed) < 300 do
          {:ok, %{status: 503, body: "unavailable"}}
        else
          send(test_pid, {:sent, body})
          {:ok, %{status: 200, body: ~s({"ok":true})}}
        end
      end)

      assert Enum.map(jobs, &run_through_outage/1) == List.duplicate(:ok, 20)

      sent = sent_bodies()
      assert length(sent) == 20

      # Once on each channel.
      assert Enum.map(names, fn name -> Enum.count(sent, &(&1 =~ name)) end) ==
               List.duplicate(2, 10)

      assert %{failure_count: 0, disabled_at: nil} = Repo.get!(SlackIntegrationSchema, slack.id)

      assert %{failure_count: 0, disabled_at: nil} =
               Repo.get!(TelegramIntegrationSchema, telegram.id)
    end
  end

  # Nothing is expected of the HTTP mock, so an attempted send ends in an error
  # rather than the discard asserted here.
  describe "a message the meeting has moved on from is dropped" do
    test "a new booking cancelled meanwhile, whose cancellation is still sent", %{host: host} do
      meeting = insert(:meeting, organizer_user: host)
      ChannelFanout.dispatch(:meeting_created, meeting)
      assert {:ok, cancelled} = Cancel.execute(meeting, caller: :organizer)
      assert cancelled.status == :cancelled

      run_channel_fanout()
      {created, cancellation} = Enum.split_with(chat_jobs(), &(event(&1) == "meeting.created"))

      assert perform_each(created) == [@overtaken, @overtaken]

      expect_sends(2)
      assert perform_each(cancellation) == [:ok, :ok]
    end

    test "a new booking moved meanwhile, whose move is still sent", %{host: host} do
      meeting = insert(:meeting, organizer_user: host)
      ChannelFanout.dispatch(:meeting_created, meeting)
      moved = update_row(meeting, start_time: DateTime.add(meeting.start_time, -1, :hour))
      ChannelFanout.dispatch(:meeting_rescheduled, moved)

      {created, move} = Enum.split_with(chat_jobs(), &(event(&1) == "meeting.created"))

      assert perform_each(created) == [@overtaken, @overtaken]

      expect_sends(2)
      assert perform_each(move) == [:ok, :ok]
    end

    test "a reschedule cancelled meanwhile", %{host: host} do
      meeting = insert(:meeting, organizer_user: host)
      ChannelFanout.dispatch(:meeting_rescheduled, meeting)
      update_row(meeting, status: :cancelled)

      assert perform_each(chat_jobs()) == [@overtaken, @overtaken]
    end

    test "a reschedule the host has since asked a new time for", %{host: host} do
      meeting = insert(:meeting, organizer_user: host)
      ChannelFanout.dispatch(:meeting_rescheduled, meeting)
      update_row(meeting, reschedule_requested_at: DateTime.utc_now(:second))

      assert perform_each(chat_jobs()) == [@overtaken, @overtaken]
    end

    test "a request answered meanwhile", %{host: host} do
      request = insert(:meeting, [organizer_user: host] ++ held())
      ChannelFanout.dispatch(:meeting_requested, request)
      update_row(request, status: :confirmed)

      assert perform_each(chat_jobs()) == [@overtaken, @overtaken]
    end

    test "a request past its deadline, not yet released", %{host: host} do
      request = insert(:meeting, [organizer_user: host] ++ held())
      ChannelFanout.dispatch(:meeting_requested, request)
      update_row(request, approval_deadline_at: from_now(-1))

      assert perform_each(chat_jobs()) == [@overtaken, @overtaken]
    end

    test "a series request past its deadline, not yet released", %{host: host} do
      request = insert(:meeting, [organizer_user: host] ++ held())
      ChannelFanout.dispatch("meeting.series_requested", request, series: %{"id" => request.id})
      update_row(request, approval_deadline_at: from_now(-1))

      assert perform_each(chat_jobs()) == [@overtaken, @overtaken]
    end

    test "a booked series cancelled meanwhile", %{host: host} do
      series = insert(:booking_series, organizer_user: host)
      first = insert(:meeting, organizer_user: host, series_id: series.id, series_position: 1)
      ChannelFanout.dispatch("meeting.series_created", first, series: %{"id" => series.id})
      update_row(series, cancelled_at: DateTime.utc_now())

      assert perform_each(chat_jobs()) == [@overtaken, @overtaken]
    end
  end

  describe "a message that still holds is sent" do
    test "a booking moved meanwhile, to an integration that hears of no moves", ctx do
      hears_only_of_new_bookings(ctx)
      meeting = insert(:meeting, organizer_user: ctx.host)
      ChannelFanout.dispatch(:meeting_created, meeting)
      moved = update_row(meeting, start_time: DateTime.add(meeting.start_time, -1, :hour))
      ChannelFanout.dispatch(:meeting_rescheduled, moved)

      expect_sends(2)
      assert perform_each(chat_jobs()) == [:ok, :ok]
    end

    test "a booking a move sent back to the host, once, to whoever hears of no moves",
         %{host: host, slack: slack} do
      update_row(slack, events: ["meeting.created"])
      meeting = insert(:meeting, organizer_user: host)
      assert {:ok, _result} = Events.meeting_created(meeting)
      run_channel_fanout()
      first = chat_jobs()
      assert Enum.map(first, &event/1) == ["meeting.created", "meeting.created"]

      regated =
        update_row(
          Repo.reload!(meeting),
          [start_time: DateTime.add(meeting.start_time, -1, :hour), announced_at: nil] ++ held()
        )

      # Telegram hears of the move once the host approves it.
      expect_sends(1)
      assert perform_each(first) == [:ok, @overtaken]

      approved = update_row(regated, status: :confirmed)
      assert {:ok, _result} = Events.meeting_created(approved)

      run_channel_fanout()
      assert [%{worker: "Tymeslot.Workers.TelegramWorker"} = move] = chat_jobs() -- first
      assert event(move) == "meeting.rescheduled"
      expect_sends(1)
      assert perform(move) == :ok
    end

    # Moving a session raises no event, so its seats are heard of only here.
    test "a seat on a session the host moved meanwhile", %{host: host} do
      session = insert(:group_meeting, organizer_user: host)
      seat = insert(:participant, meeting: session)
      ChannelFanout.dispatch(:meeting_created, SeatView.at_event(session, seat))
      update_row(session, start_time: DateTime.add(session.start_time, -1, :hour))

      expect_sends(2)
      assert perform_each(chat_jobs()) == [:ok, :ok]
    end

    test "a seat moved onto a session the host moved meanwhile", %{host: host} do
      session = insert(:group_meeting, organizer_user: host, planned: true)
      seat = insert(:participant, meeting: session)
      ChannelFanout.dispatch(:meeting_rescheduled, SeatView.at_event(session, seat))
      update_row(session, start_time: DateTime.add(session.start_time, -1, :hour))

      expect_sends(2)
      assert perform_each(chat_jobs()) == [:ok, :ok]
    end

    test "a request the host can still answer", %{host: host} do
      request = insert(:meeting, [organizer_user: host] ++ held())
      ChannelFanout.dispatch(:meeting_requested, request)

      expect_sends(2)
      assert perform_each(chat_jobs()) == [:ok, :ok]
    end

    test "a booked series with a session of its own cancelled", %{host: host} do
      series = insert(:booking_series, organizer_user: host)
      first = insert(:meeting, organizer_user: host, series_id: series.id, series_position: 1)

      ChannelFanout.dispatch("meeting.series_created", first,
        series: %{"id" => series.id, "count" => 2, "sessions" => []}
      )

      update_row(first, status: :cancelled)

      expect_sends(2)
      assert perform_each(chat_jobs()) == [:ok, :ok]
    end

    test "only the last of two moves made while the first waited", %{host: host} do
      meeting = insert(:meeting, organizer_user: host)
      ChannelFanout.dispatch(:meeting_rescheduled, meeting, acted_by: :attendee)

      moved = update_row(meeting, start_time: DateTime.add(meeting.start_time, -1, :hour))
      ChannelFanout.dispatch(:meeting_rescheduled, moved, acted_by: :attendee)

      # The same move announced again is one message.
      ChannelFanout.dispatch(:meeting_rescheduled, moved, acted_by: :attendee)

      jobs = chat_jobs()
      assert length(jobs) == 4

      {last, earlier} =
        Enum.split_with(jobs, &(&1.args["moved_to"] == DateTime.to_iso8601(moved.start_time)))

      assert perform_each(earlier) == [@overtaken, @overtaken]

      expect_sends(2)
      assert perform_each(last) == [:ok, :ok]
    end
  end

  defp hears_only_of_new_bookings(%{slack: slack, telegram: telegram}) do
    for integration <- [slack, telegram],
        do: update_row(integration, events: ["meeting.created"])
  end

  defp held do
    [
      status: :awaiting_approval,
      approval_requested_at: from_now(-60),
      approval_deadline_at: from_now(3_600)
    ]
  end

  defp from_now(seconds),
    do: DateTime.add(DateTime.utc_now(:second), seconds, :second)

  defp update_row(row, changes), do: row |> Changeset.change(changes) |> Repo.update!()

  defp chat_jobs, do: all_enqueued(worker: SlackWorker) ++ all_enqueued(worker: TelegramWorker)

  defp event(job), do: job.args["event_type"]

  defp perform_each(jobs), do: Enum.map(jobs, &perform/1)

  defp perform(job), do: worker(job).perform(%{job | attempt: max(job.attempt, 1)})

  defp worker(%Oban.Job{worker: worker}), do: Module.safe_concat([worker])

  defp expect_sends(count) do
    expect(Tymeslot.HTTPClientMock, :post, count, fn _url, _body, _headers, _opts ->
      {:ok, %{status: 200, body: ~s({"ok":true})}}
    end)
  end

  # Runs the job as Oban would from the start of the outage: again after its
  # own backoff each time it fails, until it is done or out of attempts.
  defp run_through_outage(job, attempt \\ 1, elapsed \\ 0) do
    Process.put(:elapsed, elapsed)
    job = %{job | attempt: attempt}

    case worker(job).perform(job) do
      {:error, _reason} when attempt < job.max_attempts ->
        run_through_outage(job, attempt + 1, elapsed + worker(job).backoff(job))

      result ->
        result
    end
  end

  defp sent_bodies do
    receive do
      {:sent, body} -> [body | sent_bodies()]
    after
      0 -> []
    end
  end
end
