defmodule Tymeslot.Integrations.HealthCheck.SchedulerCircuitBreakerTest do
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Integrations.HealthCheck.Scheduler
  alias Tymeslot.Integrations.Shared.ProviderBreakers
  alias Tymeslot.Integrations.Video.CircuitBreaker, as: VideoCircuitBreaker
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Workers.IntegrationHealthWorker

  @moduletag :integrations
  @moduletag :capture_log

  describe "schedule_all/1 with a self-hosted calendar whose server is down" do
    test "skips the integrations on that server and checks the rest" do
      user = insert(:user)

      down =
        insert(:calendar_integration,
          user: user,
          provider: "caldav",
          is_active: true,
          base_url: "https://dav.down.example/remote.php/dav"
        )

      up =
        insert(:calendar_integration,
          user: user,
          provider: "caldav",
          is_active: true,
          base_url: "https://dav.up.example/remote.php/dav"
        )

      # A generic CalDAV client on a `/remote.php/dav` URL is a Nextcloud
      # client, so its calls trip the host's `:nextcloud` breaker.
      trip_host_breaker(:nextcloud, "dav.down.example")

      assert :ok = Scheduler.schedule_all(force: true)

      refute_enqueued(
        worker: IntegrationHealthWorker,
        args: %{"type" => "calendar", "integration_id" => down.id}
      )

      assert_enqueued(
        worker: IntegrationHealthWorker,
        args: %{"type" => "calendar", "integration_id" => up.id}
      )
    end
  end

  describe "schedule_all/1 with a self-hosted calendar whose server may be back" do
    # An integration whose syncs are paused sends its server nothing, so the
    # breaker reads open until this check goes through it.
    test "checks it once the breaker is past its recovery time, though it still reads open" do
      host = "dav-back-#{System.unique_integer([:positive])}.example"

      integration =
        insert(:calendar_integration,
          user: insert(:user),
          provider: "caldav",
          is_active: true,
          base_url: "https://#{host}/remote.php/dav"
        )

      trip_host_breaker(:nextcloud, host)
      expire_recovery_timeout(:calendar, :nextcloud, host)

      assert %{status: :open} = CalendarCircuitBreaker.status(:nextcloud, host)
      assert :ok = Scheduler.schedule_all(force: true)

      assert_enqueued(
        worker: IntegrationHealthWorker,
        args: %{"type" => "calendar", "integration_id" => integration.id}
      )
    end
  end

  describe "schedule_all/1 with a self-hosted calendar whose server has had no traffic yet" do
    # Host breakers start on a server's first call and are reaped once idle,
    # so after a boot (or a quiet day) there is none for a healthy server.
    # The module captures logs; capture this test's own to see an error.
    test "checks it as a closed breaker, without logging an error" do
      host = "dav-fresh-#{System.unique_integer([:positive])}.example"

      fresh =
        insert(:calendar_integration,
          user: insert(:user),
          provider: "caldav",
          is_active: true,
          base_url: "https://#{host}/remote.php/dav"
        )

      assert {:error, :breaker_not_found} = CalendarCircuitBreaker.status(:nextcloud, host)

      LogCapture.attach(level: :error, scope: :test)

      assert :ok = Scheduler.schedule_all(force: true)

      log = Enum.map_join(LogCapture.drain(), "\n", &LogCapture.message_text(&1.msg))

      assert_enqueued(
        worker: IntegrationHealthWorker,
        args: %{"type" => "calendar", "integration_id" => fresh.id}
      )

      assert log == ""
    end
  end

  describe "schedule_all/1 with a self-hosted video server whose breaker room calls opened" do
    # Video probes bypass the breaker, so its stored status stays `:open`
    # after the outage until a room call goes through it again.
    test "skips the integration while the breaker is within its recovery time" do
      {integration, host} = mirotalk_integration()
      trip_video_breaker(host)

      assert :ok = Scheduler.schedule_all(force: true)

      refute_enqueued(
        worker: IntegrationHealthWorker,
        args: %{"type" => "video", "integration_id" => integration.id}
      )
    end

    test "checks it once the breaker is past its recovery time, though it still reads open" do
      {integration, host} = mirotalk_integration()
      trip_video_breaker(host)
      expire_recovery_timeout(:video, :mirotalk, host)

      assert %{status: :open} = VideoCircuitBreaker.status(:mirotalk, host)

      assert :ok = Scheduler.schedule_all(force: true)

      assert_enqueued(
        worker: IntegrationHealthWorker,
        args: %{"type" => "video", "integration_id" => integration.id}
      )
    end
  end

  describe "CalendarCircuitBreaker host breakers" do
    test "reset/2 closes the breaker a server's calls tripped" do
      host = "reset-#{System.unique_integer([:positive])}.example.com"
      trip_host_breaker(:caldav, host)

      assert :ok = CalendarCircuitBreaker.reset(:caldav, host)
      assert %{status: :closed} = CalendarCircuitBreaker.status(:caldav, host)
    end
  end

  # Fails calls through the same host breaker CalDAV traffic uses until it
  # opens. `status/2` is a call to the breaker process, queued behind the
  # outcome casts, so its answer reflects every failure recorded here.
  defp trip_host_breaker(provider, host) do
    threshold = CalendarCircuitBreaker.get_config(provider).failure_threshold

    for _attempt <- 1..threshold do
      CalendarCircuitBreaker.with_breaker(provider, [host: host], fn ->
        {:provider_error, :unreachable}
      end)
    end

    assert %{status: :open} = CalendarCircuitBreaker.status(provider, host)
  end

  defp mirotalk_integration do
    host = "video-#{System.unique_integer([:positive])}.example"

    integration =
      insert(:video_integration,
        user: insert(:user),
        provider: "mirotalk",
        is_active: true,
        base_url: "https://#{host}"
      )

    {integration, host}
  end

  defp trip_video_breaker(host) do
    threshold = VideoCircuitBreaker.get_config(:mirotalk).failure_threshold

    for _attempt <- 1..threshold do
      VideoCircuitBreaker.with_breaker(:mirotalk, [host: host], fn ->
        {:provider_error, :unreachable}
      end)
    end

    assert %{status: :open} = VideoCircuitBreaker.status(:mirotalk, host)
  end

  # The breaker measures time with System.monotonic_time/1, so move its last
  # failure past the recovery timeout rather than sleeping.
  defp expire_recovery_timeout(kind, provider, host) do
    past = System.monotonic_time(:millisecond) - :timer.hours(1)

    kind
    |> ProviderBreakers.name(provider, host)
    |> :sys.replace_state(&%{&1 | last_failure_time: past})
  end
end
