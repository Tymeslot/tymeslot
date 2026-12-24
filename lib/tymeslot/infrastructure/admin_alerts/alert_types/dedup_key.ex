defmodule Tymeslot.Infrastructure.AdminAlerts.AlertTypes.DedupKey do
  @moduledoc """
  Stable identity strings for admin alerts, reached through
  `AlertTypes.dedup_key/2`.

  The keys are hashed and stored per open dedup window
  (`Tymeslot.AdminAlertDelivery.Alert.hash/2`), so changing the key a type produces emails the
  admin again about every incident of that type still open.
  """

  alias Tymeslot.Infrastructure.AdminAlerts.AlertTypes.Messages

  @incident_step_seconds 12 * 60 * 60

  # Types keyed on one metadata field: `"<type>:<field>"`. The default is what
  # a missing field reads as; `nil` interpolates as an empty string.
  @keyed_on %{
    # One alert per ErrorTracker error.
    new_error: {:error_id, nil},
    # Anomaly messages embed per-run counts, so dedup on the anomaly kind.
    analytics_tracking_anomaly: {:kind, "unknown"},
    # The message carries the hook's refusal, whose text can differ between
    # the daily runs of one stuck deletion: one alert per stuck account.
    account_deletion_stalled: {:user_id, "unknown"},
    # A hold repeats daily for as long as the account is the last admin; one
    # alert per account per window, kept apart from a failed deletion's.
    account_deletion_held_last_admin: {:user_id, "unknown"},
    # Each failed refund is money an attendee is owed: one alert per refund.
    refund_failed: {:refund_id, "unknown"},
    # A stuck refund is reported again by every attempt that leaves it so:
    # each job whose last attempt leaves it pending, the pending-refund
    # sweep giving it a new one, and, for one whose charge's refunds Stripe
    # will not list, each wake of its job, at most a day apart. One alert
    # per refund, not one per attempt.
    refund_stuck: {:refund_id, "unknown"},
    # A refund is settled once succeeded, so it is reversed at most once.
    refund_failure_reversed: {:refund_id, "unknown"},
    # Every reconcile of the payment's refunds finds a duplicate again, and
    # one refund may be made more than twice: one alert per Stripe refund.
    refund_duplicated: {:duplicate_stripe_refund_id, "unknown"},
    # One alert per account: two accounts failing must not collapse into one.
    connect_revocation_failed: {:stripe_account_id, "unknown"},
    # Raised by the run that revokes the account, which can be repeated: one
    # alert per account.
    connect_revoked_while_settling: {:stripe_account_id, "unknown"},
    # A refused key or a revoked account fails every event from that
    # account alike: one alert per account, not one per event.
    connect_event_unmatched: {:stripe_account_id, "unknown"},
    # A volume that refuses deletes fails every one of them for the same
    # reason, so key on the reason rather than the path: one alert per cause.
    upload_delete_failed: {:reason_code, "unknown"},
    stripe_webhook_secret_missing: {:env_var, nil},
    # `Tymeslot.AbuseReports.Alerting` already bundles reports into at most
    # one alert an hour, and each carries only reports no alert has carried:
    # none is a repeat, so the key is the bundle's first report.
    abuse_report_received: {:first_report_id, "unknown"},
    # Raised for every refused report: one digest entry per host, counting them.
    abuse_report_page_limited: {:user_id, "unknown"}
  }

  @doc """
  Returns a stable identity string used to deduplicate repeat alerts.

  Defaults to the formatted message. Add a clause (or a `@keyed_on` entry)
  when the message embeds per-occurrence detail (ids, error text) that would
  defeat deduplication: a burst of permanently failed jobs from one broken
  worker should collapse into a single alert per dedup window, not one email
  per job.

  Unlike `format_message/2`, this takes the caller's raw, unscrubbed metadata:
  masking maps distinct addresses to one form (`owner@` and `olivia@` both
  become `o***@`), so a key built from a masked message could swallow a second
  person's alert. The key is only ever persisted as a SHA-256 hash (see
  `Tymeslot.AdminAlertDelivery.Alert.hash/2`), but a clause that picks its own fields should still
  key on ids rather than personal data.
  """
  @spec dedup_key(atom(), map()) :: String.t()
  def dedup_key(type, metadata) when is_map_key(@keyed_on, type) do
    {field, default} = Map.fetch!(@keyed_on, type)
    "#{type}:#{Map.get(metadata, field, default)}"
  end

  # A regression is a new incident each time the error comes back after
  # being resolved.
  def dedup_key(:error_regression, metadata) do
    "error_regression:#{Map.get(metadata, :error_id)}:#{Map.get(metadata, :occurrence_id)}"
  end

  # A sync run's batch (`Calendar.InvalidEventReport`) embeds a count and
  # sample event ids that change from run to run, so dedup on the provider,
  # integration and the run's most common reason instead: the operator needs
  # to know that one integration keeps producing unusable events, and again
  # when it starts failing in a new way, not on every run. Matched on the
  # batch's shape, so other callers of this type (the calendar audit task)
  # keep the default message-based key.
  def dedup_key(:invalid_calendar_event, %{calendar_integration_id: integration_id} = metadata) do
    provider = Map.get(metadata, :provider, "unknown")

    "invalid_calendar_event:#{provider}:#{integration_id}:#{Messages.reason_text(metadata)}"
  end

  # Call sites identify the affected recipient through whichever id they have
  # to hand (a Connect account, a booking payment, a meeting), so two different
  # hosts' bounces in the same window raise two alerts, not one. Without an id
  # the full message is the key; Postmark's rejection text usually names the
  # address, which still tells two recipients apart.
  def dedup_key(:recipient_email_rejected, metadata) do
    case Messages.recipient_email_rejected_identifier(metadata) do
      nil -> Messages.format_message(:recipient_email_rejected, metadata)
      identifier -> "recipient_email_rejected:#{identifier}"
    end
  end

  # The message names the owner only by masked address, which two owners can
  # share, so key on the calendar integration that failed instead, falling
  # back to the meeting: one alert per broken calendar and reason per window,
  # with no personal data in the key.
  def dedup_key(:calendar_sync_error, metadata) do
    source =
      cond do
        id = Map.get(metadata, :calendar_integration_id) -> "integration #{id}"
        id = Map.get(metadata, :meeting_id) -> "meeting #{id}"
        true -> "unknown"
      end

    "calendar_sync_error:#{source}:#{Messages.reason_text(metadata)}"
  end

  # Aggregate integration health alerts (`HealthCheck.Alerting`) embed a live
  # count in the message, which would change the key on every hourly run and
  # email the admin every hour for one incident. Key on the signal and its
  # threshold band instead, so a steady incident alerts once per window and a
  # worsening one (band "elevated" to "severe") alerts again. An auto-pause
  # alert also carries its run's date: each daily run reports different
  # integrations, and the next run lands just inside the 24-hour window.
  # The hourly signals carry the hour their incident began, and their recovery
  # the same hour, so a second incident on the same day alerts again instead
  # of colliding with the first. Matched on the signal shape only, so the
  # shared Telegram token alert keeps its message-based key.
  def dedup_key(:integration_health_failure, %{signal: signal, band: band} = metadata) do
    health_key([
      "integration_health_failure",
      signal,
      Map.get(metadata, :run_date),
      Map.get(metadata, :incident_started_at),
      band
    ])
  end

  def dedup_key(:integration_health_recovery, %{signal: signal} = metadata) do
    health_key([
      "integration_health_recovery",
      signal,
      Map.get(metadata, :incident_started_at)
    ])
  end

  # The queue monitor runs hourly and its messages embed each queue's live
  # job count, which changes from run to run. Key on the job state, the
  # queues affected and the band (`ObanQueueMonitorWorker`) instead, so a
  # steady incident alerts once per window, and one that spreads to another
  # queue or turns severe alerts again. The names are sorted because the
  # queue query returns them in no particular order.
  def dedup_key(type, %{affected_queues: queues} = metadata)
      when type in [:oban_queue_stuck, :oban_jobs_accumulating] and is_list(queues) do
    queue_names =
      queues
      |> Enum.map(fn {queue, _count} -> queue end)
      |> Enum.sort()
      |> Enum.join(",")

    health_key([
      Atom.to_string(type),
      Map.get(metadata, :job_state),
      queue_names,
      Map.get(metadata, :band)
    ])
  end

  # Reported by every run while it lasts, so key on the integrations: an
  # unchanged set alerts once per window, and one that gains or loses a
  # channel alerts again.
  def dedup_key(:calendar_channels_silent, metadata) do
    ids = metadata |> Map.get(:calendar_integration_ids, []) |> Enum.sort() |> Enum.join(",")
    "calendar_channels_silent:#{ids}"
  end

  # Every sweep that discards jobs is its own incident, but two sweeps that
  # each discard one job of the same worker read the same, so key on the
  # jobs themselves.
  def dedup_key(:oban_jobs_force_discarded, metadata) do
    "oban_jobs_force_discarded:#{Map.get(metadata, :discarded_by)}:#{Map.get(metadata, :job_ids)}"
  end

  # The message embeds a live failure count and the last error, which change
  # from one opening to the next, and every failed recovery probe reopens the
  # breaker. Key on the breaker, the hour its incident began and the 12-hour
  # step of the incident the alert falls in, so one outage alerts once every
  # 12 hours however long it lasts, and a new incident or another breaker
  # alerts on its own. A longer step would lose the mail breaker's alert:
  # its email job is discarded after about 14 hours of retries but holds its
  # key for the 24-hour window, so an outage of 15 to 24 hours would end with
  # nothing delivered. An alert without an incident start begins its own.
  def dedup_key(:circuit_breaker_open, metadata) do
    started_at = Map.get(metadata, :incident_started_at) || Map.get(metadata, :opened_at)
    step = incident_step(started_at, Map.get(metadata, :opened_at))

    "circuit_breaker_open:#{Map.get(metadata, :breaker)}:#{hour_bucket(started_at)}:#{step}"
  end

  # A pool pressure message embeds a live count of slow checkouts, and the
  # monitor raises one alert per window while it lasts: key on the repo and
  # the clock hour it was detected in, one alert per repo and hour.
  def dedup_key(:database_pool_pressure, metadata) do
    "database_pool_pressure:#{Map.get(metadata, :repo)}:#{hour_bucket(Map.get(metadata, :detected_at))}"
  end

  # `Security.EventBursts` already alerts once a day per source or account, but
  # on each node and afresh after a restart, so the key only has to fold
  # together the alerts of one burst. The hour keeps two accounts that share a
  # masked address apart unless both are attacked within it, and lets the next
  # day's alert of a sustained attack through the 24-hour window.
  def dedup_key(:security_event_burst, metadata) do
    health_key([
      "security_event_burst",
      Map.get(metadata, :family),
      Map.get(metadata, :source_network) || Map.get(metadata, :email_masked),
      hour_bucket(Map.get(metadata, :detected_at))
    ])
  end

  def dedup_key(type, metadata), do: Messages.format_message(type, metadata)

  defp health_key(parts), do: parts |> Enum.reject(&is_nil/1) |> Enum.join(":")

  # "2026-09-27T14:05:00Z" becomes "2026-09-27T14": the UTC hour an ISO 8601
  # timestamp falls in.
  defp hour_bucket(timestamp) when is_binary(timestamp), do: String.slice(timestamp, 0, 13)
  defp hour_bucket(_missing), do: "unknown"

  # Which 12-hour step of an incident begun at `started_at` the ISO 8601
  # instant `at` falls in: 0 for its first 12 hours, 1 for the next, and so on.
  defp incident_step(started_at, at) when is_binary(started_at) and is_binary(at) do
    with {:ok, started, _offset} <- DateTime.from_iso8601(started_at),
         {:ok, now, _offset} <- DateTime.from_iso8601(at) do
      div(max(DateTime.diff(now, started), 0), @incident_step_seconds)
    else
      _unparseable -> "unknown"
    end
  end

  defp incident_step(_started_at, _at), do: "unknown"
end
