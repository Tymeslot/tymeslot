defmodule Tymeslot.Infrastructure.AdminAlerts.AlertTypesDedupKeyTest do
  # Pins every dedup key to a literal. Keys are hashed and stored per open
  # dedup window, so a key that changes on deploy emails the admin again
  # about every incident still open.
  use ExUnit.Case, async: true

  @moduletag :infrastructure
  @moduletag :unit

  alias Tymeslot.Infrastructure.AdminAlerts.AlertTypes

  @keyed [
    {:new_error, %{error_id: 42}, "new_error:42"},
    {:error_regression, %{error_id: 42, occurrence_id: 7}, "error_regression:42:7"},
    {:analytics_tracking_anomaly, %{kind: :missing_views},
     "analytics_tracking_anomaly:missing_views"},
    {:invalid_calendar_event,
     %{calendar_integration_id: 9, provider: :google, reason_message: "no start"},
     "invalid_calendar_event:google:9:no start"},
    {:calendar_channels_silent,
     %{calendar_integration_ids: [9, 4], providers: %{"google" => 1, "outlook" => 1}},
     "calendar_channels_silent:4,9"},
    {:recipient_email_rejected, %{meeting_id: 3}, "recipient_email_rejected:meeting 3"},
    {:calendar_sync_error, %{calendar_integration_id: 9, reason_code: :timeout},
     "calendar_sync_error:integration 9:timeout"},
    {:calendar_sync_error, %{meeting_id: 3, reason_message: "gone"},
     "calendar_sync_error:meeting 3:gone"},
    {:integration_health_failure,
     %{signal: :caldav, band: "severe", run_date: "2026-11-17", incident_started_at: nil},
     "integration_health_failure:caldav:2026-11-17:severe"},
    {:integration_health_recovery, %{signal: :caldav, incident_started_at: "2026-11-17T10"},
     "integration_health_recovery:caldav:2026-11-17T10"},
    {:oban_jobs_force_discarded, %{discarded_by: "Sweeper", job_ids: "1,2"},
     "oban_jobs_force_discarded:Sweeper:1,2"},
    {:oban_queue_stuck,
     %{
       affected_queues: [{"mailers", 12}, {"default", 40}],
       job_state: "retryable",
       band: "elevated"
     }, "oban_queue_stuck:retryable:default,mailers:elevated"},
    {:oban_jobs_accumulating,
     %{affected_queues: [{"default", 1500}], threshold: 100, band: "severe"},
     "oban_jobs_accumulating:default:severe"},
    {:circuit_breaker_open,
     %{
       breaker: :stripe,
       incident_started_at: "2026-09-27T14:05:00.123456Z",
       opened_at: "2026-09-28T03:00:00Z"
     }, "circuit_breaker_open:stripe:2026-09-27T14:1"},
    {:circuit_breaker_open, %{breaker: :stripe, opened_at: "2026-09-27T14:05:00Z"},
     "circuit_breaker_open:stripe:2026-09-27T14:0"},
    {:database_pool_pressure, %{repo: "Repo", detected_at: "2026-09-27T14:05:00Z"},
     "database_pool_pressure:Repo:2026-09-27T14"},
    {:account_deletion_stalled, %{user_id: 11}, "account_deletion_stalled:11"},
    {:account_deletion_held_last_admin, %{user_id: 11}, "account_deletion_held_last_admin:11"},
    {:refund_failed, %{refund_id: "rf_1", booking_payment_id: 12}, "refund_failed:rf_1"},
    {:refund_stuck, %{refund_id: "rf_1", attempt: 9}, "refund_stuck:rf_1"},
    {:refund_failure_reversed, %{refund_id: "rf_1"}, "refund_failure_reversed:rf_1"},
    {:refund_duplicated, %{refund_id: "rf_1", duplicate_stripe_refund_id: "re_2"},
     "refund_duplicated:re_2"},
    {:connect_revocation_failed, %{stripe_account_id: "acct_1"},
     "connect_revocation_failed:acct_1"},
    {:connect_revoked_while_settling, %{stripe_account_id: "acct_1", booking_payment_ids: ["a"]},
     "connect_revoked_while_settling:acct_1"},
    {:connect_event_unmatched, %{stripe_account_id: "acct_1", event_id: "evt_1"},
     "connect_event_unmatched:acct_1"},
    {:upload_delete_failed, %{reason_code: :eacces}, "upload_delete_failed:eacces"},
    {:stripe_webhook_secret_missing, %{env_var: "STRIPE_WEBHOOK_SECRET"},
     "stripe_webhook_secret_missing:STRIPE_WEBHOOK_SECRET"},
    {:security_event_burst,
     %{
       family: :failed_logins_by_source,
       source_network: "203.0.113.0/24",
       detected_at: "2026-12-15T14:05:00Z"
     }, "security_event_burst:failed_logins_by_source:203.0.113.0/24:2026-12-15T14"},
    {:security_event_burst,
     %{
       family: :failed_logins_by_account,
       email_masked: "a***@example.com",
       detected_at: "2026-12-15T14:05:00Z"
     }, "security_event_burst:failed_logins_by_account:a***@example.com:2026-12-15T14"},
    {:security_event_burst, %{family: :honeypot_trips, detected_at: "2026-12-15T14:05:00Z"},
     "security_event_burst:honeypot_trips:2026-12-15T14"},
    {:user_registered_hook_failed, %{user_id: 11, reason_code: :timeout},
     "Registration hook failed on its final attempt for user 11; its record is missing (timeout)"}
  ]

  # A missing field defaults to "unknown" for most types, but `:new_error`
  # and `:stripe_webhook_secret_missing` interpolate nil as an empty string.
  @empty [
    {:new_error, "new_error:"},
    {:error_regression, "error_regression::"},
    {:analytics_tracking_anomaly, "analytics_tracking_anomaly:unknown"},
    {:calendar_channels_silent, "calendar_channels_silent:"},
    {:recipient_email_rejected, "Recipient permanently undeliverable: unknown"},
    {:calendar_sync_error, "calendar_sync_error:unknown:unknown"},
    {:oban_jobs_force_discarded, "oban_jobs_force_discarded::"},
    {:oban_queue_stuck, "Oban queues stuck with unknown jobs: []"},
    {:oban_jobs_accumulating, "Oban job accumulation detected (threshold: unknown): []"},
    {:circuit_breaker_open, "circuit_breaker_open::unknown:unknown"},
    {:database_pool_pressure, "database_pool_pressure::unknown"},
    {:account_deletion_stalled, "account_deletion_stalled:unknown"},
    {:account_deletion_held_last_admin, "account_deletion_held_last_admin:unknown"},
    {:refund_failed, "refund_failed:unknown"},
    {:refund_stuck, "refund_stuck:unknown"},
    {:refund_failure_reversed, "refund_failure_reversed:unknown"},
    {:refund_duplicated, "refund_duplicated:unknown"},
    {:connect_revocation_failed, "connect_revocation_failed:unknown"},
    {:connect_revoked_while_settling, "connect_revoked_while_settling:unknown"},
    {:connect_event_unmatched, "connect_event_unmatched:unknown"},
    {:upload_delete_failed, "upload_delete_failed:unknown"},
    {:stripe_webhook_secret_missing, "stripe_webhook_secret_missing:"},
    {:security_event_burst, "security_event_burst:unknown"},
    {:invalid_calendar_event, "Invalid calendar event: unknown"},
    {:integration_health_recovery, "Integration health recovered"}
  ]

  test "each type's key for representative metadata is unchanged" do
    mismatches =
      for {type, metadata, expected} <- @keyed,
          (actual = AlertTypes.dedup_key(type, metadata)) != expected,
          do: {type, metadata, actual}

    assert mismatches == []
  end

  test "each type's key for empty metadata is unchanged" do
    mismatches =
      for {type, expected} <- @empty,
          (actual = AlertTypes.dedup_key(type, %{})) != expected,
          do: {type, actual}

    assert mismatches == []
  end

  test "a field present with a nil value is interpolated as an empty string" do
    assert AlertTypes.dedup_key(:account_deletion_stalled, %{user_id: nil}) ==
             "account_deletion_stalled:"

    assert AlertTypes.dedup_key(:new_error, %{error_id: nil}) == "new_error:"
  end
end
