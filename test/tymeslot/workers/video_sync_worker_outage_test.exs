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
  import Tymeslot.WorkerTestHelpers, only: [persisted_job: 2]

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

  # What Nextcloud answers for an API it does not know.
  defp talk_switched_off, do: ocs(998)

  defp ocs(statuscode),
    do: Jason.encode!(%{"ocs" => %{"meta" => %{"statuscode" => statuscode}, "data" => []}})
end
