defmodule Tymeslot.Workers.VideoSyncWorkerInFlightTest do
  @moduledoc """
  A change to a booking or calendar event made while an earlier one is still
  being sent to the video provider reaches the provider too, and after it.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :video

  import Ecto.Query, only: [from: 2]
  import Mox
  import Tymeslot.MeetingTestHelpers
  import Tymeslot.WorkerTestHelpers, only: [running_job: 2]

  alias Ecto.Changeset
  alias Tymeslot.CalendarGrid.EventVideoRoomSchema
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Infrastructure.HTTPClient
  alias Tymeslot.Repo
  alias Tymeslot.Workers.SnoozePolicy
  alias Tymeslot.Workers.VideoSync.InFlight
  alias Tymeslot.Workers.VideoSyncWorker
  alias Tymeslot.ZoomOAuthHelperMock

  setup :verify_on_exit!

  setup do
    %{user: user} = create_user_with_profile()
    stub(ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)
    %{user: user, integration: insert(:zoom_video_integration, user: user)}
  end

  describe "a change made while an earlier one is being sent" do
    test "queues its own job for a booking, which waits and then sends the later time", ctx do
      meeting =
        insert_meeting_for_user(ctx.user, %{
          video_integration_id: ctx.integration.id,
          video_room_id: "111"
        })

      args = %{"meeting_id" => meeting.id, "action" => "update"}
      first = running_job(VideoSyncWorker, args)

      # Moved again after the running job read the meeting.
      later = DateTime.add(meeting.start_time, 7200)

      meeting
      |> Changeset.change(start_time: later, end_time: DateTime.add(later, 1800))
      |> Repo.update!()

      assert {:ok, :scheduled} = VideoSyncWorker.enqueue(meeting.id, "update")
      second = started(waiting_job(args))

      assert {:snooze, seconds} = VideoSyncWorker.perform(second)
      assert seconds in 10..15

      finish(first)

      expect(HTTPClientMock, :request, fn :patch, _url, body, _headers, _opts ->
        assert Jason.decode!(body)["start_time"] == DateTime.to_iso8601(later)
        {:ok, %Req.Response{status: 204, body: ""}}
      end)

      assert :ok = VideoSyncWorker.perform(second)
    end

    test "queues its own job for the room of a calendar event, which waits", ctx do
      room = insert_event_room(ctx.user, ctx.integration, "555")
      other = insert_event_room(ctx.user, ctx.integration, "556")
      running_job(VideoSyncWorker, %{"event_room_id" => room.id, "action" => "update"})

      assert {:ok, :scheduled} = VideoSyncWorker.enqueue_event_room(room.id, "update")
      job = started(waiting_job(%{"event_room_id" => room.id, "action" => "update"}))
      assert {:snooze, _seconds} = VideoSyncWorker.perform(job)

      # Another event's room is not held up by it.
      assert {:ok, :scheduled} = VideoSyncWorker.enqueue_event_room(other.id, "update")
      job = started(waiting_job(%{"event_room_id" => other.id, "action" => "update"}))

      expect(HTTPClientMock, :request, fn :patch, url, _body, _headers, _opts ->
        assert url =~ "/meetings/556"
        {:ok, %Req.Response{status: 204, body: ""}}
      end)

      assert :ok = VideoSyncWorker.perform(job)
    end

    test "holds a delete behind the update still being sent", ctx do
      meeting =
        insert_meeting_for_user(ctx.user, %{
          video_integration_id: ctx.integration.id,
          video_room_id: "111"
        })

      running_job(VideoSyncWorker, %{"meeting_id" => meeting.id, "action" => "update"})
      assert {:ok, :scheduled} = VideoSyncWorker.enqueue(meeting.id, "delete")

      job = started(waiting_job(%{"meeting_id" => meeting.id, "action" => "delete"}))
      assert {:snooze, _seconds} = VideoSyncWorker.perform(job)
    end

    test "goes ahead once the slowest change would have ended, as the job may have died", ctx do
      meeting =
        insert_meeting_for_user(ctx.user, %{
          video_integration_id: ctx.integration.id,
          video_room_id: "111"
        })

      args = %{"meeting_id" => meeting.id, "action" => "update"}
      running_job(VideoSyncWorker, args)
      assert {:ok, :scheduled} = VideoSyncWorker.enqueue(meeting.id, "update")
      job = started(waiting_job(args))

      expect(HTTPClientMock, :request, fn :patch, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 204, body: ""}}
      end)

      waits = InFlight.max_waits()

      # Zoom refreshes, is refused, refreshes again and repeats the change.
      slowest =
        2 * HTTPClient.request_budget_ms(:post) + 2 * HTTPClient.request_budget_ms(:patch)

      assert waits * 10_000 >= slowest

      assert {:snooze, _seconds} = VideoSyncWorker.perform(waited(job, waits - 1))
      assert :ok = VideoSyncWorker.perform(waited(job, waits))
    end

    test "waits as long after an outage, and leaves the patience for one whole", ctx do
      meeting =
        insert_meeting_for_user(ctx.user, %{
          video_integration_id: ctx.integration.id,
          video_room_id: "111"
        })

      args = %{"meeting_id" => meeting.id, "action" => "update"}
      running_job(VideoSyncWorker, args)
      assert {:ok, :scheduled} = VideoSyncWorker.enqueue(meeting.id, "update")
      job = %{started(waiting_job(args)) | meta: %{"snoozed" => 9}}

      assert {:snooze, _seconds} = VideoSyncWorker.perform(job)

      waited = Repo.reload!(job)
      assert waited.meta["in_line_waits"] == 1

      assert SnoozePolicy.executions(%{waited | meta: %{"snoozed" => 10, "in_line_waits" => 1}}) ==
               SnoozePolicy.executions(%{waited | meta: %{"snoozed" => 9}})
    end
  end

  defp waited(job, times),
    do: %{job | meta: %{"snoozed" => times, "in_line_waits" => times}}

  defp waiting_job(args) do
    [job] = all_enqueued(worker: VideoSyncWorker, args: args)
    job
  end

  # As the queue hands it over, once the running job has started.
  defp started(job),
    do: %{job | attempt: 1, attempted_at: DateTime.add(DateTime.utc_now(), 1, :second)}

  defp finish(job),
    do: Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: "completed"])

  defp insert_event_room(user, integration, room_id) do
    starts_at = DateTime.add(DateTime.utc_now(:second), 86_400)

    Repo.insert!(%EventVideoRoomSchema{
      user_id: user.id,
      video_integration_id: integration.id,
      provider: "zoom",
      event_uid: "grid-event-#{room_id}",
      room_id: room_id,
      lobby_opens_at: starts_at,
      ends_at: DateTime.add(starts_at, 3600)
    })
  end
end
