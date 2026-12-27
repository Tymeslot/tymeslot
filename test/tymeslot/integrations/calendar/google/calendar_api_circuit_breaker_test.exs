defmodule Tymeslot.Integrations.Calendar.Google.CalendarAPICircuitBreakerTest do
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :integrations
  @moduletag :calendar

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Integrations.Calendar.Google.CalendarAPI
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.SyncGoogleCalendarWorker

  describe "bootstrap_sync/1 circuit breaker integration" do
    test "propagates {:error, :circuit_open} when circuit breaker is open" do
      CalendarCircuitBreaker.reset(:google)
      on_exit(fn -> CalendarCircuitBreaker.reset(:google) end)

      user = insert(:user)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "google",
          access_token_encrypted: Encryption.encrypt("valid_token"),
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600)
        )

      # Trip the Google circuit breaker (threshold is 5).
      Enum.each(1..5, fn _i ->
        CalendarCircuitBreaker.call(:google, fn -> {:provider_error, :api_failure} end)
      end)

      assert %{status: :open} = CalendarCircuitBreaker.status(:google)
      assert {:error, :circuit_open} = CalendarAPI.bootstrap_sync(integration)
    end
  end

  # Every host's sync shares the one Google breaker.
  describe "a limit met by one host's sync" do
    setup do
      with_scoped_config(:tymeslot, google_calendar_api_module: CalendarAPI)
      %{busy: google_integration("busy-host"), other: google_integration("other-host")}
    end

    defp google_integration(token) do
      insert(:calendar_integration,
        user: insert(:user),
        provider: "google",
        access_token_encrypted: Encryption.encrypt(token),
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600),
        google_sync_token: "sync-token"
      )
    end

    # Google refuses the busy host with `reason` and serves everybody else.
    defp refuse_busy_host(reason) do
      stub(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, headers, _opts ->
        if inspect(headers) =~ "busy-host" do
          error = %{
            "code" => 403,
            "message" => "Limit Exceeded",
            "errors" => [%{"domain" => "usageLimits", "reason" => reason}]
          }

          {:ok, %Req.Response{status: 403, body: Jason.encode!(%{"error" => error})}}
        else
          body = Jason.encode!(%{"items" => [], "nextSyncToken" => "next-token"})
          {:ok, %Req.Response{status: 200, body: body}}
        end
      end)
    end

    defp sync(integration),
      do: perform_job(SyncGoogleCalendarWorker, %{"calendar_integration_id" => integration.id})

    test "leaves the other hosts syncing when it is that host's own", ctx do
      refuse_busy_host("userRateLimitExceeded")

      for _attempt <- 1..6, do: assert({:error, _reason} = sync(ctx.busy))

      assert %{status: :closed} = CalendarCircuitBreaker.status(:google)
      assert :ok = sync(ctx.other)
    end

    test "pauses every host when it is the whole project's", ctx do
      refuse_busy_host("dailyLimitExceeded")

      for _attempt <- 1..5, do: assert({:error, _reason} = sync(ctx.busy))

      assert %{status: :open} = CalendarCircuitBreaker.status(:google)
      assert {:snooze, 120} = sync(ctx.other)
    end
  end
end
