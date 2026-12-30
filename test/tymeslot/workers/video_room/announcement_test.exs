defmodule Tymeslot.Workers.VideoRoom.AnnouncementTest do
  @moduledoc """
  A reschedule's announcement, held by `Tymeslot.Workers.VideoRoomWorker`
  until the room it moved the meeting onto exists.

  Every test schedules the job the way a reschedule does and runs what it
  enqueued, so the encoding is exercised as well as the delivery.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :video

  import Mox
  import Tymeslot.Factory
  import Tymeslot.WorkerTestHelpers
  import Tymeslot.Test.ChannelFanoutJobs, only: [run_channel_fanout: 0]

  alias Tymeslot.EmailServiceMock
  alias Tymeslot.Meetings.{MeetingQueries, MeetingSchema}
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Webhooks
  alias Tymeslot.Workers.ChannelFanoutWorker
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.VideoRoom.Announcement
  alias Tymeslot.Workers.{VideoRoomWorker, WebhookWorker}

  setup :verify_on_exit!

  describe "a reschedule held for its room" do
    setup do
      scenario = setup_video_scenario()

      {:ok, _webhook} =
        Webhooks.create_webhook(
          scenario.user.id,
          %{
            name: "Reschedules",
            url: "https://example.com/hooks/reschedules",
            events: ["meeting.rescheduled"]
          },
          recent_auth(scenario.user.id)
        )

      test_pid = self()

      stub(EmailServiceMock, :send_reschedule_email_to_organizer, fn _email, _details ->
        {:ok, :sent}
      end)

      stub(EmailServiceMock, :send_reschedule_email_to_attendee, fn _email, details ->
        send(test_pid, {:reschedule_emails, details})
        {:ok, :sent}
      end)

      Map.put(scenario, :original, moved_back(scenario.meeting))
    end

    test "is announced with the join link once the room exists",
         %{meeting: meeting, original: original} do
      args = schedule_reschedule(meeting, original)
      expect_mirotalk_success()

      assert :ok = perform_job(VideoRoomWorker, args)

      Oban.drain_queue(queue: :emails)
      assert_received {:reschedule_emails, details}
      assert details.attendee_video_url =~ "https://test.mirotalk.com/join/test-room-123"
      assert details.original_start_time == original.start_time
      run_channel_fanout()
      assert_enqueued(worker: WebhookWorker, args: %{"event_type" => "meeting.rescheduled"})
    end

    test "is announced without a link when the room can never be created", %{user: user} do
      start_time = DateTime.utc_now() |> DateTime.add(3, :day) |> DateTime.truncate(:second)

      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          organizer_email: user.email,
          video_integration_id: nil,
          start_time: start_time,
          end_time: DateTime.add(start_time, 30, :minute)
        )

      assert {:discard, "Video integration missing"} =
               perform_job(
                 VideoRoomWorker,
                 schedule_reschedule(meeting, moved_back(meeting)),
                 attempt: 1
               )

      Oban.drain_queue(queue: :emails)
      assert_received {:reschedule_emails, %{attendee_video_url: nil}}
      run_channel_fanout()
      assert_enqueued(worker: WebhookWorker, args: %{"event_type" => "meeting.rescheduled"})
    end

    test "is left to a later reschedule of the same meeting",
         %{meeting: meeting, original: original} do
      args = schedule_reschedule(meeting, original)

      # Moved again before the room was created: that reschedule told the
      # attendees about the meeting as it now is, and this job's email would
      # announce a move to a time the meeting no longer has.
      {:ok, _moved} =
        MeetingQueries.update_meeting(meeting, %{
          start_time: DateTime.add(meeting.start_time, 2, :hour),
          end_time: DateTime.add(meeting.end_time, 2, :hour)
        })

      expect_mirotalk_success()

      assert :ok = perform_job(VideoRoomWorker, args)

      Oban.drain_queue(queue: :emails)
      refute_received {:reschedule_emails, _details}
      run_channel_fanout()
      refute_enqueued(worker: WebhookWorker)
      assert Repo.get!(MeetingSchema, meeting.id).video_room_id
    end

    test "is announced by the retry when its emails could not be queued",
         %{meeting: meeting, original: original} do
      job = schedule_job(meeting, original)
      expect_mirotalk_success()

      assert {:error, {:announcement_failed, _reason}} = refusing_emails(fn -> run(job, 1) end)
      refute_enqueued(worker: EmailWorker)
      refute_enqueued(worker: ChannelFanoutWorker)

      assert :ok = run(job, 2)

      Oban.drain_queue(queue: :emails)
      assert_received {:reschedule_emails, details}
      assert details.attendee_video_url =~ "https://test.mirotalk.com/join/test-room-123"
      assert_enqueued(worker: ChannelFanoutWorker)
    end

    # Executions 6 and up follow the fallback attempt, but follow nothing that
    # went out.
    test "is announced by the next recovery attempt when the first could not queue it",
         %{meeting: meeting, original: original} do
      job = schedule_job(meeting, original)
      refuse_connections()

      assert {:error, {:announcement_failed, _reason}} = refusing_emails(fn -> run(job, 5) end)
      refute_enqueued(worker: EmailWorker)

      assert {:snooze, _seconds} = run(job, 6)
      Oban.drain_queue(queue: :emails)
      assert_received {:reschedule_emails, %{attendee_video_url: nil}}

      assert {:snooze, _seconds} = run(job, 7)
      Oban.drain_queue(queue: :emails)
      refute_received {:reschedule_emails, _details}
    end

    # Recovery has announced such a job's reschedule, but has nothing on the job
    # to show for it.
    test "is not announced again by a job queued before it recorded its announcement",
         %{meeting: meeting, original: original} do
      %{args: args} = schedule_job(meeting, original)
      expect_mirotalk_success()

      assert :ok = perform_job(VideoRoomWorker, args, attempt: 6, meta: %{})

      Oban.drain_queue(queue: :emails)
      refute_received {:reschedule_emails, _details}
    end

    test "is not announced again by a room arriving after recovery announced it",
         %{meeting: meeting, original: original} do
      job = schedule_job(meeting, original)
      refuse_connections()

      assert {:snooze, _seconds} = run(job, 5)
      Oban.drain_queue(queue: :emails)
      assert_received {:reschedule_emails, %{attendee_video_url: nil}}

      expect_mirotalk_success()

      assert :ok = run(job, 6)

      # The attendee is sent the link on its own, not the move a second time.
      %{attendee_email: attendee} = meeting

      expect(EmailServiceMock, :send_video_link_to_attendee, fn ^attendee, _details ->
        {:ok, :sent}
      end)

      Oban.drain_queue(queue: :emails)
      refute_received {:reschedule_emails, _details}
      assert Repo.get!(MeetingSchema, meeting.id).video_room_id
    end

    test "does not spend the booking's once-only confirmation",
         %{meeting: meeting, original: original} do
      expect_mirotalk_success()

      assert :ok = perform_job(VideoRoomWorker, schedule_reschedule(meeting, original))

      assert Repo.get!(MeetingSchema, meeting.id).announced_at == nil
    end
  end

  describe "scheduling" do
    test "each reschedule of a meeting gets its own announcing job" do
      meeting = insert(:meeting)
      first_move = %{meeting | start_time: DateTime.add(meeting.start_time, 1, :day)}
      second_move = %{first_move | start_time: DateTime.add(first_move.start_time, 1, :day)}

      schedule = &VideoRoomWorker.schedule_video_room_creation_with_reschedule_announcement/2

      assert :ok = schedule.(first_move, meeting)
      assert :ok = schedule.(first_move, meeting)
      assert :ok = schedule.(second_move, first_move)

      # The repeat of the first move is the same announcement and collapses
      # into its job. The second move is a different one, and the uniqueness
      # window includes completed jobs, so deduplicating it against the first
      # would leave the attendees never told of it.
      assert [_first, _second] = all_enqueued(worker: VideoRoomWorker)

      assert_enqueued(
        worker: VideoRoomWorker,
        args: %{
          "meeting_id" => meeting.id,
          "announce" => "rescheduled",
          "previous_start_time" => DateTime.to_iso8601(first_move.start_time),
          "start_time" => DateTime.to_iso8601(second_move.start_time)
        }
      )
    end

    test "a reschedule's args read back as the announcement they encode" do
      meeting = insert(:meeting)
      moved = %{meeting | start_time: DateTime.add(meeting.start_time, 1, :day)}

      decoded =
        moved
        |> Announcement.rescheduled(meeting)
        |> Announcement.to_args()
        |> Jason.encode!()
        |> Jason.decode!()
        |> Announcement.from_args()

      assert {:rescheduled, %{start_time: previous_start, end_time: previous_end}, to, []} =
               decoded

      assert previous_start == meeting.start_time
      assert previous_end == meeting.end_time
      assert to == moved.start_time
    end

    test "a host's move reads back as the host's" do
      meeting = insert(:meeting)
      moved = %{meeting | start_time: DateTime.add(meeting.start_time, 1, :day)}

      decoded =
        moved
        |> Announcement.rescheduled(meeting, moved_by: :host, acted_by: :calendar)
        |> Announcement.to_args()
        |> Jason.encode!()
        |> Jason.decode!()
        |> Announcement.from_args()

      assert {:rescheduled, _previous, _to, [moved_by: :host, acted_by: :calendar]} = decoded
    end

    # Jobs enqueued before `moved_by` was carried have no such key; they
    # announce the reschedule as the attendee's, as they always did.
    test "args without moved_by read back as an attendee's reschedule" do
      meeting = insert(:meeting)

      args = %{
        "announce" => "rescheduled",
        "previous_start_time" => DateTime.to_iso8601(meeting.start_time),
        "previous_end_time" => DateTime.to_iso8601(meeting.end_time),
        "start_time" => DateTime.to_iso8601(DateTime.add(meeting.start_time, 1, :day))
      }

      assert {:rescheduled, _previous, _to, []} = Announcement.from_args(args)
    end
  end

  defp moved_back(meeting),
    do: %{meeting | start_time: DateTime.add(meeting.start_time, -1, :day)}

  # `job` as Oban would run it at `execution`, with what earlier runs recorded.
  defp run(job, execution) do
    perform_job(%{
      Repo.reload!(job)
      | attempt: execution,
        state: "executing",
        attempted_at: DateTime.utc_now()
    })
  end

  defp refusing_emails(fun) do
    JobRefusal.with_refused_inserts(JobRefusal.worker(EmailWorker), :queue_not_available, fun)
  end

  defp refuse_connections do
    stub(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
      {:error, %Req.TransportError{reason: :econnrefused}}
    end)
  end

  defp schedule_reschedule(meeting, original), do: schedule_job(meeting, original).args

  defp schedule_job(meeting, original) do
    assert :ok =
             VideoRoomWorker.schedule_video_room_creation_with_reschedule_announcement(
               meeting,
               original
             )

    [job] = all_enqueued(worker: VideoRoomWorker, args: %{"meeting_id" => meeting.id})
    job
  end
end
