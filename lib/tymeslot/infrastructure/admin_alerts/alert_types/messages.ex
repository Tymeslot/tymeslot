defmodule Tymeslot.Infrastructure.AdminAlerts.AlertTypes.Messages do
  @moduledoc """
  Human-readable messages for admin alert types, reached through
  `AlertTypes.format_message/2`. Every type in Core's own registry has a
  clause here; a provider's types are formatted by the provider.
  """

  @doc """
  Formats a human-readable message for the given alert type and metadata.

  Expects metadata already passed through `PIIScrubber.scrub/1`: the message
  reaches Logger and the persisted Oban job args, so it reads masked keys
  (`owner_email_masked`) and relies on the scrubber's sweep of free-form
  strings rather than masking anything itself.

  `dedup_key/2`'s message-based fallbacks (the default clause and
  `:recipient_email_rejected` without an id) call this on raw, unscrubbed
  metadata. That is safe only because the dedup key is SHA-256 hashed before
  it is stored (`Tymeslot.AdminAlertDelivery.Alert.hash/2`); a key built that way must never be
  logged raw.
  """
  @spec format_message(atom(), map()) :: String.t()
  def format_message(:calendar_sync_error, metadata) do
    email = Map.get(metadata, :owner_email_masked, "unknown")
    "Calendar sync error for #{email}: #{reason_text(metadata)}"
  end

  # Aggregate signals (`HealthCheck.Alerting`) describe many integrations, so
  # the summary is the whole message rather than one integration's.
  def format_message(:integration_health_failure, %{signal: _signal, summary: summary}),
    do: summary

  def format_message(:integration_health_failure, metadata) do
    integration_id = Map.get(metadata, :integration_id, "unknown")

    case Map.get(metadata, :summary) do
      nil -> "Integration health check failed for integration #{integration_id}"
      summary -> "#{summary} (integration #{integration_id})"
    end
  end

  def format_message(:integration_health_recovery, metadata) do
    Map.get(metadata, :summary, "Integration health recovered")
  end

  def format_message(:oban_queue_stuck, metadata) do
    queues = Map.get(metadata, :affected_queues, [])
    state = Map.get(metadata, :job_state, "unknown")
    "Oban queues stuck with #{state} jobs: #{inspect(queues)}"
  end

  def format_message(:oban_jobs_accumulating, metadata) do
    queues = Map.get(metadata, :affected_queues, [])
    threshold = Map.get(metadata, :threshold, "unknown")
    "Oban job accumulation detected (threshold: #{threshold}): #{inspect(queues)}"
  end

  def format_message(:oban_jobs_force_discarded, metadata) do
    count = Map.get(metadata, :count, "unknown")
    discarded_by = Map.get(metadata, :discarded_by, "unknown")
    jobs = Map.get(metadata, :jobs, "unknown")
    "#{discarded_by} discarded #{count} Oban jobs that never finished: #{jobs}"
  end

  def format_message(:circuit_breaker_open, %{old_state: :half_open} = metadata) do
    breaker = Map.get(metadata, :breaker, "unknown")
    last_error = Map.get(metadata, :last_error) || "unknown"

    case outage(metadata) do
      nil ->
        "Circuit breaker #{breaker} reopened: its recovery probe failed " <>
          "(last error: #{last_error})"

      {since, minutes} ->
        "Circuit breaker #{breaker} has been failing for #{duration(minutes)}, since " <>
          "#{Calendar.strftime(since, "%Y-%m-%d %H:%M")} UTC: its latest recovery probe " <>
          "failed too (last error: #{last_error})"
    end
  end

  def format_message(:circuit_breaker_open, metadata) do
    breaker = Map.get(metadata, :breaker, "unknown")
    count = Map.get(metadata, :failure_count) || "unknown"
    last_error = Map.get(metadata, :last_error) || "unknown"
    "Circuit breaker #{breaker} opened after #{count} failures (last error: #{last_error})"
  end

  def format_message(:database_pool_pressure, metadata) do
    repo = Map.get(metadata, :repo, "unknown")
    count = Map.get(metadata, :slow_checkouts, "unknown")
    threshold = Map.get(metadata, :threshold_ms, "unknown")
    window = Map.get(metadata, :window_seconds, "unknown")

    "Database pool pressure on #{repo}: #{count} queries waited more than #{threshold} ms " <>
      "for a connection in the last #{window} seconds"
  end

  def format_message(:stripe_webhook_secret_missing, metadata) do
    env_var = Map.get(metadata, :env_var, "unknown")
    summary = Map.get(metadata, :summary, "Stripe webhooks are rejected")
    "#{env_var} is not set: #{summary}"
  end

  def format_message(type, metadata) when type in [:new_error, :error_regression] do
    kind = metadata |> Map.get(:kind, "unknown") |> to_string() |> String.trim_leading("Elixir.")
    source = Map.get(metadata, :source_function, "unknown")
    "#{Map.get(metadata, :summary)}: #{kind} in #{source}: #{reason_text(metadata)}"
  end

  def format_message(:account_deletion_held_last_admin, metadata) do
    user_id = Map.get(metadata, :user_id, "unknown")

    "Account deletion for user #{user_id} is on hold: the account is the last admin who can " <>
      "sign in. Make another account an admin and the deletion goes ahead on its next daily " <>
      "check; the owner can still restore the account meanwhile"
  end

  def format_message(:account_deletion_stalled, metadata) do
    user_id = Map.get(metadata, :user_id, "unknown")
    detail = Map.get(metadata, :reason_message, "unknown")

    "Account deletion for user #{user_id} failed after every retry (#{detail}); the daily " <>
      "sweep tries again, but the account stays past its deletion date until the cause is fixed"
  end

  # The refund row is settled `failed`, so nothing retries it; the payment
  # id is what the operator needs to find the charge.
  def format_message(:refund_failed, metadata) do
    get = &Map.get(metadata, &1, "unknown")

    "Refund #{get.(:refund_id)} (#{get.(:source)}) of booking payment " <>
      "#{get.(:booking_payment_id)} failed: #{get.(:failure_code)}. The attendee is still " <>
      "owed the money; refund the booking from the host's payments settings or the " <>
      "Stripe dashboard"
  end

  def format_message(:refund_failure_reversed, metadata) do
    get = &Map.get(metadata, &1, "unknown")

    "Refund #{get.(:refund_id)} of booking payment #{get.(:booking_payment_id)}, reported " <>
      "as failed (#{get.(:failure_code)}), was made at Stripe after all as " <>
      "#{get.(:stripe_refund_id)} and is now recorded. The earlier failure alert is void: " <>
      "the attendee has been refunded, so refund nothing by hand" <> host_told(metadata)
  end

  def format_message(:refund_duplicated, metadata) do
    get = &Map.get(metadata, &1, "unknown")

    "Stripe made a second refund, #{get.(:duplicate_stripe_refund_id)} of " <>
      "#{get.(:duplicate_amount_cents)} cents, for refund #{get.(:refund_id)} of booking " <>
      "payment #{get.(:booking_payment_id)}, which records #{get.(:stripe_refund_id)}: the " <>
      "attendee has been refunded twice. Check the charge in the Stripe dashboard and settle " <>
      "the difference with the host and the attendee"
  end

  def format_message(:refund_stuck, metadata) do
    get = &Map.get(metadata, &1, "unknown")

    "Refund #{get.(:refund_id)} (#{get.(:source)}) of booking payment " <>
      "#{get.(:booking_payment_id)} is still pending after #{get.(:attempt)} attempts: " <>
      "Tymeslot cannot tell whether Stripe made it. Tymeslot keeps trying; check the " <>
      "charge in the Stripe dashboard, then record what Stripe did with " <>
      ~s|Tymeslot.Release.settle_stuck_refund("#{get.(:refund_id)}", | <>
      ~s|{:succeeded, "re_…", charge_refunded_cents}) through bin/tymeslot rpc, | <>
      "or with :failed in place of the tuple if Stripe never made it"
  end

  # The job is unique per account, so once the cause is fixed the way to try
  # again is to retry this one.
  def format_message(:connect_revocation_failed, metadata) do
    account = Map.get(metadata, :stripe_account_id, "unknown")
    job_id = Map.get(metadata, :oban_job_id, "unknown")

    "Revoking Tymeslot's access to Stripe account #{account} failed on every attempt " <>
      "(#{reason_text(metadata)}); the account is no longer connected in Tymeslot but " <>
      "still authorises it. Once the cause is fixed, retry Oban job #{job_id}, or remove " <>
      "Tymeslot from the account's authorised apps in the Stripe dashboard"
  end

  def format_message(:connect_revoked_while_settling, metadata) do
    account = Map.get(metadata, :stripe_account_id, "unknown")
    ids = Map.get(metadata, :booking_payment_ids, [])

    "Tymeslot no longer has access to Stripe account #{account}, which its host " <>
      "disconnected, and waited two weeks for #{length(ids)} payment(s) of cancelled " <>
      "bookings still to be refunded: booking payments #{Enum.join(ids, ", ")}. Tymeslot " <>
      "can no longer refund them; ask the host to check each one in their Stripe dashboard " <>
      "and refund any that has arrived"
  end

  def format_message(:connect_event_unmatched, metadata) do
    get = &Map.get(metadata, &1, "unknown")

    "Stripe event #{get.(:event_type)} #{get.(:event_id)} from account " <>
      "#{get.(:stripe_account_id)} was acknowledged without a booking match: its payment " <>
      "intent #{get.(:payment_intent_id)} could not be read (#{reason_text(metadata)}). " <>
      "Any refund or dispute on charge #{get.(:charge_id)} is not recorded in Tymeslot; " <>
      "check the charge in the Stripe dashboard"
  end

  # One alert per run of `DeadChannelAlertWorker`, naming every integration.
  def format_message(:calendar_channels_silent, metadata) do
    ids = Map.get(metadata, :calendar_integration_ids, [])

    providers =
      metadata
      |> Map.get(:providers, %{})
      |> Enum.sort()
      |> Enum.map_join(", ", fn {provider, count} -> "#{count} #{provider}" end)

    "#{length(ids)} calendar push channel(s) stopped announcing changes (#{providers}), so " <>
      "those calendars update up to 15 minutes late: integrations #{Enum.join(ids, ", ")}"
  end

  # One alert per integration and sync run (`Calendar.InvalidEventReport`).
  def format_message(:invalid_calendar_event, %{count: count} = metadata) do
    provider = Map.get(metadata, :provider, "unknown")
    integration_id = Map.get(metadata, :calendar_integration_id, "unknown")
    samples = Map.get(metadata, :sample_events, "unknown")

    summary =
      Map.get(metadata, :summary, "#{count} invalid #{provider} calendar event(s) skipped")

    "#{summary} for integration #{integration_id} " <>
      "(most common reason: #{reason_text(metadata)}). First affected: #{samples}"
  end

  def format_message(:invalid_calendar_event, metadata) do
    Map.get(metadata, :summary, "Invalid calendar event: #{reason_text(metadata)}")
  end

  def format_message(:analytics_tracking_anomaly, metadata) do
    kind = Map.get(metadata, :kind, "unknown")
    "Booking analytics tracking anomaly: #{kind}"
  end

  def format_message(:recipient_email_rejected, metadata) do
    summary = Map.get(metadata, :summary, "Recipient permanently undeliverable")
    reason = Map.get(metadata, :reason_message, "unknown")

    labels =
      Enum.reject(
        [recipient_email_rejected_identifier(metadata), recipients_label(metadata)],
        &is_nil/1
      )

    case labels do
      [] -> "#{summary}: #{reason}"
      labels -> "#{summary} (#{Enum.join(labels, ", ")}): #{reason}"
    end
  end

  # A configured email (a payment notice, say) is lost once Oban stops
  # retrying; the job id is what the operator needs to find and resend it.
  # Keyed by the job, so each lost email raises its own alert.
  def format_message(:configured_email_exhausted, metadata) do
    template = Map.get(metadata, :template, "unknown")
    job_id = Map.get(metadata, :job_id, "unknown")

    "Email from template #{template} was not sent after its final attempt (job #{job_id}); " <>
      "it will not be retried (#{reason_text(metadata)})"
  end

  # The hook's record of the sign-up (terms acceptance, say) is lost once
  # Oban stops retrying; the user id is what the operator needs to restore it.
  def format_message(:user_registered_hook_failed, metadata) do
    user_id = Map.get(metadata, :user_id, "unknown")

    "Registration hook failed on its final attempt for user #{user_id}; " <>
      "its record is missing (#{reason_text(metadata)})"
  end

  # A path outside the upload directory was refused, not attempted: the row
  # that named it is what needs a look, and the file must not be deleted.
  def format_message(:upload_delete_failed, %{reason_code: :path_traversal_attempt} = metadata) do
    path = Map.get(metadata, :file_path, "unknown")

    "Deleting uploaded file #{path} was refused: the path is outside the upload directory; " <>
      "check the record that points at it"
  end

  # A replaced or removed upload is still on disk, unreferenced.
  def format_message(:upload_delete_failed, metadata) do
    path = Map.get(metadata, :file_path, "unknown")

    "Uploaded file #{path} could not be deleted and is still on disk; " <>
      "remove it by hand (#{reason_text(metadata)})"
  end

  # Every retry is spent: personal files outlive the account they belonged to.
  def format_message(:account_files_delete_failed, metadata) do
    profile_id = Map.get(metadata, :profile_id, "unknown")
    paths = Map.get(metadata, :paths, "unknown")

    "Uploaded files of deleted profile #{profile_id} could not be removed after every retry; " <>
      "delete #{paths} by hand (#{reason_text(metadata)})"
  end

  # Each family of events (`Security.EventBursts`) words its own summary.
  def format_message(:security_event_burst, metadata) do
    Map.get(metadata, :summary, "Burst of security events")
  end

  # Counts only: the reporters' own words, free text from the public
  # internet, are in the context rows, one per quoted report.
  def format_message(:abuse_report_received, metadata) do
    count = Map.get(metadata, :report_count, "unknown")
    pages = Map.get(metadata, :page_count, "unknown")
    reasons = Map.get(metadata, :reasons, "unknown")

    "#{count} abuse report(s) about #{pages} page(s): #{reasons}." <>
      counted(metadata, :unquoted_count, "more are stored but not quoted below") <>
      counted(metadata, :waiting_count, "more wait for the next alert")
  end

  def format_message(:abuse_report_page_limited, metadata) do
    username = Map.get(metadata, :username, "unknown")
    user_id = Map.get(metadata, :user_id, "unknown")

    "More abuse reports about /#{username} (user #{user_id}) came in than one host's pages " <>
      "may receive; the excess was refused and is not stored"
  end

  def format_message(type, _metadata) do
    "Alert: #{type}"
  end

  @doc false
  # Shared with `AlertTypes.DedupKey`, which keys a rejection on the same id.
  @spec recipient_email_rejected_identifier(map()) :: String.t() | nil
  def recipient_email_rejected_identifier(metadata) do
    cond do
      id = Map.get(metadata, :connect_account_id) -> "connect account #{id}"
      id = Map.get(metadata, :booking_payment_id) -> "booking payment #{id}"
      id = Map.get(metadata, :meeting_id) -> "meeting #{id}"
      true -> nil
    end
  end

  # When the breaker's incident started and how many minutes it had lasted when
  # the breaker opened again. Nil for a breaker that does not say.
  defp outage(%{incident_started_at: started_at, opened_at: opened_at})
       when is_binary(started_at) and is_binary(opened_at) do
    with {:ok, since, _offset} <- DateTime.from_iso8601(started_at),
         {:ok, opened, _offset} <- DateTime.from_iso8601(opened_at) do
      {since, max(DateTime.diff(opened, since, :minute), 0)}
    else
      _unreadable -> nil
    end
  end

  defp outage(_metadata), do: nil

  defp duration(0), do: "less than a minute"
  defp duration(minutes) when minutes < 60, do: count(minutes, "minute")

  defp duration(minutes) do
    case {div(minutes, 60), rem(minutes, 60)} do
      {hours, 0} -> count(hours, "hour")
      {hours, rest} -> "#{count(hours, "hour")} #{count(rest, "minute")}"
    end
  end

  defp count(1, unit), do: "1 #{unit}"
  defp count(n, unit), do: "#{n} #{unit}s"

  defp counted(metadata, key, what) do
    case Map.get(metadata, key) do
      n when is_integer(n) and n > 0 -> " #{n} #{what}."
      _none -> ""
    end
  end

  # A refund the host decided emails the host when it fails.
  defp host_told(%{host_may_have_been_told: true}),
    do: ". The host may have been emailed that it failed: tell them it was made"

  defp host_told(_metadata), do: ""

  defp recipients_label(metadata) do
    case Map.get(metadata, :recipients_masked) do
      recipients when is_binary(recipients) and recipients != "" -> "to #{recipients}"
      _none -> nil
    end
  end

  # The reason as `AdminAlerts.report/2` flattens it: the normalised message,
  # falling back to the bare code for callers that set only that. Providers
  # reach it through `AlertTypes.reason_text/1`.
  @doc false
  @spec reason_text(map()) :: term()
  def reason_text(metadata) do
    Map.get(metadata, :reason_message) || Map.get(metadata, :reason_code, "unknown")
  end
end
