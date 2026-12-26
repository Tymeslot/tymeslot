defmodule Tymeslot.Infrastructure.AdminAlerts.AlertTypesOperationalTest do
  use ExUnit.Case, async: true

  @moduletag :infrastructure

  alias Tymeslot.Infrastructure.AdminAlerts.AlertTypes
  alias Tymeslot.Infrastructure.AdminAlerts.PIIScrubber

  # The notifier formats the scrubbed metadata, so the tests do too: a key the
  # scrubber redacts would otherwise pass here and read "[REDACTED]" in the
  # real alert.
  defp message(type, metadata), do: AlertTypes.format_message(type, PIIScrubber.scrub(metadata))

  describe ":circuit_breaker_open" do
    @incident_start "2026-09-27T14:01:00.000000Z"

    defp breaker(name, opened_at, incident_started_at \\ @incident_start) do
      %{
        breaker: name,
        incident_started_at: incident_started_at,
        opened_at: opened_at,
        failure_count: 5,
        old_state: :half_open
      }
    end

    defp breaker_key(metadata), do: AlertTypes.dedup_key(:circuit_breaker_open, metadata)

    test "is a warning" do
      assert %{severity: :warning} = AlertTypes.get(:circuit_breaker_open)
    end

    test "a long outage keeps one key for each 12 hours it lasts" do
      keys =
        Enum.map(
          [
            "2026-09-27T14:01:00Z",
            "2026-09-27T20:30:00Z",
            "2026-09-28T02:00:59Z",
            "2026-09-28T02:01:00Z",
            "2026-09-28T13:59:00Z",
            "2026-09-28T14:01:00Z",
            "2026-09-28T23:00:00Z"
          ],
          &breaker_key(breaker("google", &1))
        )

      assert Enum.dedup(keys) == [
               "circuit_breaker_open:google:2026-09-27T14:0",
               "circuit_breaker_open:google:2026-09-27T14:1",
               "circuit_breaker_open:google:2026-09-27T14:2"
             ]
    end

    test "a new incident and another breaker each alert on their own" do
      first = breaker("google", "2026-09-27T15:30:00Z")

      refute breaker_key(first) ==
               breaker_key(breaker("google", "2026-09-27T15:30:00Z", "2026-09-27T15:10:00Z"))

      refute breaker_key(first) == breaker_key(breaker("zoom", "2026-09-27T15:30:00Z"))
    end

    test "an alert without an incident start is keyed as the start of its own" do
      alert = %{breaker("google", "2026-09-27T14:59:00Z") | incident_started_at: nil}

      assert breaker_key(alert) == "circuit_breaker_open:google:2026-09-27T14:0"
    end

    test "names the breaker, the failure count and the last error" do
      text =
        message(:circuit_breaker_open, %{
          breaker: "google",
          old_state: :closed,
          failure_count: 5,
          last_error: "timeout"
        })

      assert text == "Circuit breaker google opened after 5 failures (last error: timeout)"
    end

    test "says when a recovery probe reopened the breaker" do
      text =
        message(:circuit_breaker_open, %{
          breaker: "google",
          old_state: :half_open,
          failure_count: 5,
          last_error: "HTTP 503"
        })

      assert text ==
               "Circuit breaker google reopened: its recovery probe failed (last error: HTTP 503)"
    end

    test "says how long the breaker has been failing when a probe reopens it" do
      for {opened_at, lasted} <- [
            {"2026-09-27T14:01:30.000000Z", "less than a minute"},
            {"2026-09-27T14:02:00.000000Z", "1 minute"},
            {"2026-09-27T15:01:00.000000Z", "1 hour"},
            {"2026-09-28T16:15:20.000000Z", "26 hours 14 minutes"}
          ] do
        alert = Map.put(breaker("google", opened_at), :last_error, "HTTP 503")

        assert message(:circuit_breaker_open, alert) ==
                 "Circuit breaker google has been failing for #{lasted}, since 2026-09-27 14:01 " <>
                   "UTC: its latest recovery probe failed too (last error: HTTP 503)"
      end
    end

    test "leaves the length of the outage out when its start is not known" do
      alert = breaker("google", "2026-09-27T14:59:00Z", nil)

      assert message(:circuit_breaker_open, alert) ==
               "Circuit breaker google reopened: its recovery probe failed (last error: unknown)"
    end
  end

  describe "queue monitor alerts" do
    defp stuck(queues, overrides \\ %{}) do
      Map.merge(
        %{affected_queues: queues, job_state: "available", threshold: 10, band: "elevated"},
        overrides
      )
    end

    defp queue_key(metadata, type \\ :oban_queue_stuck), do: AlertTypes.dedup_key(type, metadata)

    test "one incident keeps its key while the job counts change from run to run" do
      first = stuck([{"default", 15}, {"mailers", 30}])
      next_hour = stuck([{"mailers", 41}, {"default", 22}])

      refute message(:oban_queue_stuck, first) == message(:oban_queue_stuck, next_hour)
      assert queue_key(first) == queue_key(next_hour)

      accumulating = %{affected_queues: [{"default", 150}], threshold: 100, band: "elevated"}
      grown = %{accumulating | affected_queues: [{"default", 420}]}

      assert queue_key(accumulating, :oban_jobs_accumulating) ==
               queue_key(grown, :oban_jobs_accumulating)
    end

    test "alerts again when the incident turns severe, spreads or concerns another job state" do
      base = stuck([{"default", 15}])

      for other <- [
            stuck([{"default", 150}], %{band: "severe"}),
            stuck([{"default", 15}, {"mailers", 12}]),
            stuck([{"default", 15}], %{job_state: "retryable"})
          ] do
        refute queue_key(base) == queue_key(other), "same key as base: #{inspect(other)}"
      end
    end
  end

  describe ":stripe_webhook_secret_missing" do
    test "is an error, deduplicated per secret" do
      assert %{severity: :error} = AlertTypes.get(:stripe_webhook_secret_missing)

      platform = %{env_var: "STRIPE_WEBHOOK_SECRET", summary: "a"}
      connect = %{env_var: "STRIPE_CONNECT_WEBHOOK_SECRET", summary: "a"}

      refute AlertTypes.dedup_key(:stripe_webhook_secret_missing, platform) ==
               AlertTypes.dedup_key(:stripe_webhook_secret_missing, connect)
    end

    test "names the missing variable" do
      text =
        message(:stripe_webhook_secret_missing, %{
          env_var: "STRIPE_CONNECT_WEBHOOK_SECRET",
          summary: "Booking payment webhooks are rejected"
        })

      assert text =~ "STRIPE_CONNECT_WEBHOOK_SECRET is not set"
      assert text =~ "Booking payment webhooks are rejected"
    end
  end

  describe ":database_pool_pressure" do
    defp pressure(repo, detected_at, count),
      do: %{
        repo: repo,
        detected_at: detected_at,
        slow_checkouts: count,
        threshold_ms: 500,
        window_seconds: 60
      }

    test "is a warning, deduplicated per repo within one hour" do
      assert %{severity: :warning} = AlertTypes.get(:database_pool_pressure)

      assert AlertTypes.dedup_key(
               :database_pool_pressure,
               pressure("Tymeslot.Repo", "2026-09-27T14:01:00Z", 25)
             ) ==
               AlertTypes.dedup_key(
                 :database_pool_pressure,
                 pressure("Tymeslot.Repo", "2026-09-27T14:30:00Z", 80)
               )

      refute AlertTypes.dedup_key(
               :database_pool_pressure,
               pressure("Tymeslot.Repo", "2026-09-27T14:01:00Z", 25)
             ) ==
               AlertTypes.dedup_key(
                 :database_pool_pressure,
                 pressure("Tymeslot.SaasRepo", "2026-09-27T14:01:00Z", 25)
               )
    end

    test "states how many queries waited too long, and over what window" do
      text =
        message(:database_pool_pressure, pressure("Tymeslot.Repo", "2026-09-27T14:01:00Z", 25))

      assert text ==
               "Database pool pressure on Tymeslot.Repo: 25 queries waited more than 500 ms " <>
                 "for a connection in the last 60 seconds"
    end
  end
end
