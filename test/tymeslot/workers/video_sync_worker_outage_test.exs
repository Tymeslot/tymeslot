defmodule Tymeslot.Workers.VideoSyncWorkerOutageTest do
  @moduledoc """
  What becomes of the video-room sync jobs when a provider is down for longer
  than their ordinary retries and waits.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :video

  import Mox
  import Tymeslot.MeetingTestHelpers
  import Tymeslot.WorkerTestHelpers, only: [persisted_job: 2, persisted_job: 3]

  alias Ecto.Changeset
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Video.CircuitBreaker, as: VideoCircuitBreaker
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.VideoSyncWorker

  setup :verify_on_exit!

  # A room a booking let go of is known to the job alone, so an outage must not
  # be what leaves it with the provider.
  describe "perform/1, an outage longer than a release job's retries" do
    test "waits a day after the last failed attempt, and deletes the room then" do
      %{meeting: meeting, integration: integration} = talk_meeting("outage.example.com")
      job = persisted_job(VideoSyncWorker, release_args(meeting, integration))

      expect(HTTPClientMock, :request, 2, fn :delete, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 503, body: ""}}
      end)

      assert {:error, _reason} = VideoSyncWorker.perform(%{job | attempt: job.max_attempts - 1})
      assert {:snooze, 86_400} = VideoSyncWorker.perform(%{job | attempt: job.max_attempts})

      expect(HTTPClientMock, :request, fn :delete, url, _body, _headers, _opts ->
        assert url =~ "/abc123xy"
        {:ok, %Req.Response{status: 200, body: ocs(200)}}
      end)

      assert :ok =
               VideoSyncWorker.perform(%{Repo.reload!(job) | attempt: job.max_attempts})
    end

    test "waits a day while Talk is switched off" do
      %{meeting: meeting, integration: integration} = talk_meeting("switched-off.example.com")
      job = persisted_job(VideoSyncWorker, release_args(meeting, integration))

      expect(HTTPClientMock, :request, fn :delete, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 404, body: talk_switched_off()}}
      end)

      assert {:snooze, 86_400} = VideoSyncWorker.perform(%{job | attempt: job.max_attempts})
    end

    test "waits a day once the waits for an open breaker are spent" do
      host = "release-breaker.example.com"
      on_exit(fn -> VideoCircuitBreaker.reset(:nextcloud_talk, host) end)
      %{meeting: meeting, integration: integration} = talk_meeting(host)
      trip_talk_breaker(host)
      job = persisted_job(VideoSyncWorker, release_args(meeting, integration))

      assert {:snooze, 86_400} = VideoSyncWorker.perform(%{job | meta: %{"snoozed" => 9}})
    end

    test "waits a day once the waits for a throttling provider are spent" do
      %{meeting: meeting, integration: integration} =
        talk_meeting("release-throttled.example.com")

      job = persisted_job(VideoSyncWorker, release_args(meeting, integration))

      expect(HTTPClientMock, :request, fn :delete, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 429, body: ""}}
      end)

      assert {:snooze, 86_400} =
               VideoSyncWorker.perform(%{
                 job
                 | attempt: job.max_attempts,
                   meta: %{"snoozed" => 9}
               })
    end

    test "leaves a booking's own room to the nightly scan" do
      %{meeting: meeting} = talk_meeting("booking-outage.example.com")

      job =
        persisted_job(VideoSyncWorker, %{"meeting_id" => meeting.id, "action" => "delete"})

      expect(HTTPClientMock, :request, fn :delete, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 503, body: ""}}
      end)

      assert {:error, _reason} = VideoSyncWorker.perform(%{job | attempt: job.max_attempts})
      assert Repo.reload!(meeting).video_room_id == "abc123xy"
    end
  end

  # Nothing else sends a booking's update again after an outage.
  describe "perform/1, an outage that outlasts a booking's update" do
    @update_spent %{attempt: 5, max_attempts: 5}

    test "waits, and sends the booking's time as it is when the provider is back" do
      %{meeting: meeting} = talk_meeting("long-outage.example.com")
      meeting = starting_in(meeting, 10, :day)
      job = update_job(meeting)

      expect(HTTPClientMock, :request, fn :put, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 503, body: ""}}
      end)

      assert {:snooze, 86_400} = VideoSyncWorker.perform(Map.merge(job, @update_spent))

      # Moved again while the job waited: the later time is the one sent.
      moved = starting_in(meeting, 12, :day)
      test_pid = self()

      stub(HTTPClientMock, :request, fn _method, url, body, _headers, _opts ->
        send(test_pid, {:sent, url, body})
        {:ok, %Req.Response{status: 200, body: ocs(200)}}
      end)

      assert :ok = job |> Repo.reload!() |> Map.put(:attempt, 1) |> VideoSyncWorker.perform()
      assert Enum.any?(sent_bodies(), &(&1 =~ to_string(DateTime.to_unix(moved.start_time))))
    end

    test "waits once the snooze budget for an open breaker is spent" do
      host = "long-breaker.example.com"
      on_exit(fn -> VideoCircuitBreaker.reset(:nextcloud_talk, host) end)

      %{meeting: meeting} = talk_meeting(host)
      job = meeting |> starting_in(10, :day) |> update_job(meta: %{"snoozed" => 9})
      trip_talk_breaker(host)

      assert {:snooze, 86_400} = VideoSyncWorker.perform(job)
    end

    test "tries again well before a meeting that is near" do
      %{meeting: meeting} = talk_meeting("near-meeting.example.com")
      talk_unavailable()

      day_ahead = meeting |> starting_in(24, :hour) |> update_job()
      assert {:snooze, seconds} = VideoSyncWorker.perform(Map.merge(day_ahead, @update_spent))
      assert_in_delta seconds, 12 * 3600, 60

      Repo.delete_all(Oban.Job)
      about_to_start = meeting |> starting_in(10, :minute) |> update_job()

      assert {:snooze, 1800} =
               VideoSyncWorker.perform(Map.merge(about_to_start, @update_spent))
    end

    test "ends once the meeting is over" do
      %{meeting: meeting} = talk_meeting("over-meeting.example.com")
      talk_unavailable()
      job = meeting |> starting_in(-2, :day) |> update_job()

      assert {:discard, reason} = VideoSyncWorker.perform(Map.merge(job, @update_spent))
      assert VideoSyncWorker.expected_outcome?(reason)
      assert Repo.reload!(job).meta["day_waits"] == nil
    end
  end

  defp release_args(meeting, integration),
    do: %{
      "action" => "release",
      "meeting_id" => meeting.id,
      "room_id" => meeting.video_room_id,
      "video_provider" => meeting.video_provider,
      "video_integration_id" => integration.id,
      "organizer_user_id" => meeting.organizer_user_id
    }

  defp trip_talk_breaker(host) do
    %{failure_threshold: threshold} = VideoCircuitBreaker.get_config(:nextcloud_talk)

    Enum.each(1..threshold, fn _i ->
      VideoCircuitBreaker.call_with_host(:nextcloud_talk, host, fn ->
        {:provider_error, :simulated_outage}
      end)
    end)

    assert %{status: :open} = VideoCircuitBreaker.status(:nextcloud_talk, host)
  end

  # Each test gets its own server, so the failures one test induces never open
  # the per-host breaker another test calls through.
  defp talk_meeting(host) do
    %{user: user} = create_user_with_profile()
    base_url = "https://" <> host

    integration =
      insert(:video_integration,
        user: user,
        provider: "nextcloud_talk",
        base_url: base_url,
        client_id_encrypted: Encryption.encrypt("organiser"),
        client_secret_encrypted: Encryption.encrypt("Abcde-Fghij-Klmno-Pqrst-Uvwxy"),
        provider_account_id: base_url <> "||organiser"
      )

    meeting =
      insert_meeting_for_user(user, %{
        video_integration_id: integration.id,
        video_provider: "nextcloud_talk",
        video_room_id: "abc123xy"
      })

    %{meeting: meeting, integration: integration}
  end

  defp update_job(meeting, opts \\ []),
    do: persisted_job(VideoSyncWorker, %{"meeting_id" => meeting.id, "action" => "update"}, opts)

  defp starting_in(meeting, amount, unit) do
    start_time = DateTime.add(DateTime.utc_now(:second), amount, unit)

    meeting
    |> Changeset.change(start_time: start_time, end_time: DateTime.add(start_time, 1, :hour))
    |> Repo.update!()
  end

  defp talk_unavailable do
    stub(HTTPClientMock, :request, fn _method, _url, _body, _headers, _opts ->
      {:ok, %Req.Response{status: 503, body: ""}}
    end)
  end

  defp sent_bodies do
    receive do
      {:sent, _url, body} -> [to_string(body) | sent_bodies()]
    after
      0 -> []
    end
  end

  # What Nextcloud answers for an API it does not know.
  defp talk_switched_off, do: ocs(998)

  defp ocs(statuscode),
    do: Jason.encode!(%{"ocs" => %{"meta" => %{"statuscode" => statuscode}, "data" => []}})
end
