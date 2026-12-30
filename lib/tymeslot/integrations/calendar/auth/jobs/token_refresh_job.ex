defmodule Tymeslot.Integrations.Calendar.TokenRefreshJob do
  @moduledoc """
  Background job for refreshing calendar OAuth tokens with intelligent retry strategy.

  This job runs periodically to refresh OAuth tokens that are about to expire,
  ensuring continuous access to calendar APIs for both Google and Outlook.

  The sweep, on the Oban crontab hourly, enqueues one job per integration
  whose token expires within the next two hours, starting at a random point
  in the next half hour and unique until it has finished (waiting, running,
  retrying or snoozed), and each job refreshes with that same window as its
  buffer, so a token is renewed ahead of expiry rather than by the first
  API call to find it expired. A token whose expiry moved on since the job
  read the integration was refreshed by someone else in the meantime (an API
  call, a connection test), and the job then does nothing. The refresh takes
  the same lock as every other refresh of the integration, so it never
  overlaps one.

  Overrides `c:Oban.Worker.backoff/1` with a schedule optimised for token refresh
  timing:
  - Fast initial retries for transient issues
  - Longer backoffs to avoid rate limiting
  - Takes advantage of 2-hour refresh buffer
  """

  use Oban.Worker,
    queue: :calendar_integrations,
    max_attempts: 8

  require Logger

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.AppEnv
  alias Tymeslot.Infrastructure.BreakerOutcome
  alias Tymeslot.Infrastructure.ExpectedJobOutcome
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Logging.Redactor
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationWebhookQueries
  alias Tymeslot.Integrations.Calendar.Tokens
  alias Tymeslot.Integrations.Shared.ReauthHandling
  alias Tymeslot.Integrations.Shared.RetryAfterMessage
  alias Tymeslot.Workers.Backoff
  alias Tymeslot.Workers.ReauthOutcome
  alias Tymeslot.Workers.RetryHelpers
  alias Tymeslot.Workers.SnoozePolicy

  @refresh_threshold_hours 2
  @lock_timeout_snooze_seconds 60
  # A snooze costs no attempt (Oban 2.24), so `max_attempts` never ends a
  # job that keeps snoozing; these bound the two waits by executions.
  @max_lock_waits 12
  @max_rate_limit_waits 12
  @max_rate_limit_wait_seconds 600
  @sweep_spread_seconds 1800

  @doc """
  Custom backoff strategy optimized for token refresh.

  Since we start refreshing 2 hours before expiration, we can afford
  longer backoffs to avoid rate limiting while still having plenty of buffer time.

  Oban's default would exhaust all eight attempts in roughly six minutes, abandoning
  the refresh with almost the whole buffer unused.
  """
  @impl Oban.Worker
  @spec backoff(Oban.Job.t()) :: non_neg_integer()
  def backoff(%Oban.Job{attempt: attempt}) do
    # 1s and 3s for a network hiccup, 10s for a temporary issue, then 5, 15
    # and 30 minutes to stay clear of rate limits, capped at an hour.
    Backoff.ladder(attempt, [1, 3, 10, 300, 900, 1_800, 3_600])
  end

  @behaviour ExpectedJobOutcome

  # The integration is gone, or its grant expired and only the owner can
  # reconnect it. Any other refusal is recorded.
  @integration_gone "Integration not found"
  # Another refresh of the integration held its lock through every wait. That
  # refresh is the one renewing the token, and the next sweep enqueues a new
  # job if the token is still due.
  @lock_held "Another refresh held the integration's lock through every wait"

  @impl ExpectedJobOutcome
  def expected_outcome?(reason) when reason in [@integration_gone, @lock_held], do: true

  def expected_outcome?(reason) when is_binary(reason) do
    case String.split(reason, ReauthHandling.discard_reason(), parts: 2) do
      ["", ""] -> true
      ["", ": " <> cause] -> ReauthHandling.rejection_cause(cause) == :expired_grant
      _other -> false
    end
  end

  def expected_outcome?(_reason), do: false

  @impl Oban.Worker
  def perform(
        %Oban.Job{id: job_id, attempt: attempt, args: %{"integration_id" => integration_id}} =
          job
      ) do
    # Single integration refresh (for retry jobs)
    case CalendarIntegrationQueries.get(integration_id) do
      {:error, :not_found} ->
        {:discard, @integration_gone}

      {:error, :requires_reencryption, integration} ->
        ReauthOutcome.handle_reauth_required(integration)

      {:ok, integration} ->
        refresh_integration_token(
          integration,
          [job_id: job_id, attempt: attempt],
          SnoozePolicy.executions(job)
        )
    end
  end

  def perform(%Oban.Job{}) do
    # Bulk refresh for periodic job
    refresh_expiring_tokens()
  end

  @spec refresh_expiring_tokens() :: :ok
  defp refresh_expiring_tokens do
    threshold = DateTime.add(DateTime.utc_now(), @refresh_threshold_hours, :hour)

    # Refresh Google Calendar tokens
    Enum.each(
      CalendarIntegrationWebhookQueries.list_expiring_google_tokens(threshold),
      &schedule_individual_refresh/1
    )

    # Refresh Outlook Calendar tokens
    Enum.each(
      CalendarIntegrationWebhookQueries.list_expiring_outlook_tokens(threshold),
      &schedule_individual_refresh/1
    )

    :ok
  end

  # One job per integration until it has finished, however long that takes:
  # a sweep must not enqueue a second refresh for a token whose first is still
  # waiting, running, retrying or snoozed, as each one is a real token request.
  # The start is spread over half an hour so a sweep does not land every
  # refresh on the queue's few slots at once.
  defp schedule_individual_refresh(%CalendarIntegrationSchema{id: id}) do
    %{"integration_id" => id}
    |> new(
      schedule_in: :rand.uniform(@sweep_spread_seconds),
      unique: [
        keys: [:integration_id],
        period: :infinity,
        states: [:available, :scheduled, :executing, :retryable]
      ]
    )
    |> Oban.insert()
  end

  # Private functions

  defp refresh_integration_token(
         %CalendarIntegrationSchema{provider: provider} = integration,
         job_meta,
         executions
       ) do
    meta = Keyword.merge(job_meta, user_id: integration.user_id)

    result = refresh_recording_crashes(integration)

    log_failure(result, integration, meta)

    case result do
      {:ok, _updated_integration} ->
        # Tokens.refresh_oauth_token handles persistence already
        :ok

      {:error, :lock_timeout} ->
        # Another refresh of this integration held the lock for longer than
        # the wait. Come back once it has finished: by then the token is
        # either refreshed, and this job does nothing, or still due.
        Logger.info(
          "Token refresh deferred: another refresh holds the lock",
          Keyword.merge(meta, integration_id: integration.id, provider: provider)
        )

        case SnoozePolicy.snooze_or_exhaust(executions,
               max_snoozes: @max_lock_waits,
               base_seconds: @lock_timeout_snooze_seconds
             ) do
          {:snooze, _seconds} = snooze -> snooze
          :exhausted -> {:discard, @lock_held}
        end

      {:error, :integration_not_found} ->
        # Deleted after `perform/1` read it; there is nothing left to refresh,
        # and nothing to write a failure to.
        {:discard, @integration_gone}

      {:error, :requires_reencryption} ->
        # The row stopped decrypting after `perform/1` read it. Tokens has
        # already flagged it, so there is nothing left to retry.
        {:discard, ReauthHandling.discard_reason()}

      {:error, {type, msg}} ->
        handle_refresh_error(integration, "#{type}: #{msg}", executions)

      {:error, reason} ->
        handle_refresh_error(integration, reason, executions)
    end
  end

  defp handle_refresh_error(integration, reason, executions) do
    case categorize_error(reason) do
      :permanent ->
        # Only the owner can fix this, so ask them to reconnect rather than
        # deactivating: a deactivated integration reads as paused on the
        # dashboard, sends no email, and drops out of the health probe that
        # could otherwise correct the verdict.
        #
        # The discard reason is what an operator sees on the job record, so it
        # carries the OAuth error code, which the flag alone does not.
        with {:discard, message} <-
               ReauthOutcome.handle_reauth_required(integration,
                 cause: ReauthHandling.rejection_cause(reason)
               ) do
          {:discard, "#{message}: #{reason}"}
        end

      :rate_limited ->
        persist_refresh_failure(integration, refresh_failure_message())
        wait_out_rate_limit(reason, executions)

      :retryable ->
        # Let Oban handle retry with our custom backoff
        persist_refresh_failure(integration, refresh_failure_message())

        {:error, "#{reason}"}
    end
  end

  # A rate limit is waited out for the delay the provider asked for, up to
  # `@max_rate_limit_wait_seconds`, since a waiting job keeps the sweep from
  # queueing another for its integration. Once the waits are spent it fails like
  # any other retryable refusal, so the remaining attempts back off and the job
  # ends, recorded, when they run out.
  defp wait_out_rate_limit(reason, executions) do
    case SnoozePolicy.snooze_or_exhaust(executions,
           max_snoozes: @max_rate_limit_waits,
           base_seconds:
             RetryHelpers.clamp_retry_after(RetryAfterMessage.parse(reason),
               min: 10,
               max: @max_rate_limit_wait_seconds,
               default: 300
             )
         ) do
      {:snooze, _seconds} = snooze -> snooze
      :exhausted -> {:error, "#{reason}"}
    end
  end

  # The provider's error body never reaches here, but a reason can quote one,
  # so it is redacted like any other provider text.
  defp log_failure({:ok, _integration}, _integration_row, _meta), do: :ok

  defp log_failure({:error, reason}, integration, meta) do
    Logger.warning(
      "Calendar token refresh failed",
      Keyword.merge(meta,
        integration_id: integration.id,
        provider: integration.provider,
        reason: Redactor.redact(LogFormat.reason(reason))
      )
    )
  end

  # A crash is a bug, so it fails the job and Oban retries it and reports it;
  # the owner sees it in `sync_error` like any other failed refresh.
  defp refresh_recording_crashes(integration) do
    Tokens.refresh_oauth_token(integration,
      buffer_seconds: @refresh_threshold_hours * 3600,
      lock_timeout: AppEnv.get_env(:tymeslot, :token_refresh_lock_timeout_ms, 60_000)
    )
  rescue
    exception ->
      persist_refresh_failure(integration, refresh_failure_message())
      reraise exception, __STACKTRACE__
  end

  # The wording the dashboard shows in `sync_error`. A fixed msgid, left
  # untranslated for the card to translate in the owner's locale, because the
  # integration card translates the stored English by looking it up as one: the
  # refresh reason (an OAuth error code or an exception's text) is for the log
  # line `log_failure/3` writes, not for the owner, and a sentence built from it
  # could never be translated.
  defp refresh_failure_message do
    dgettext_noop(
      "integrations_calendar",
      "Tymeslot could not renew its access to this calendar. It will try again shortly."
    )
  end

  # A flagged integration's `sync_error` already carries the reason the owner
  # needs to act on (no calendar selected, deleted booking calendar, expired
  # grant). A refresh failure diagnostic is a different, unrelated cause
  # hitting the same field, so it must not clobber that reason.
  defp persist_refresh_failure(%{needs_reauth: true}, _error_msg), do: :ok

  defp persist_refresh_failure(integration, error_msg) do
    CalendarIntegrationQueries.update(integration, %{sync_error: error_msg})
  end

  # `:permanent` means "the provider refused the credential and only the owner
  # can fix it": it flags the integration and sends a reconnection email that
  # cannot be recalled. So the verdict comes from the OAuth error code the
  # provider returned, matched as a whole word by the same rule the breaker
  # and the health check use (`BreakerOutcome.permanent_credential_error?/1`).
  # An unparseable 400 body, `invalid_request` or `unsupported_grant_type` is
  # no revoked grant, and is retried.
  #
  # A refreshed token that failed to persist, or our own provider
  # misconfiguration, is a failure on our side: retrying it is cheap and
  # telling the owner their credentials were rejected would be wrong. So is a
  # refusal of our own OAuth app (`BreakerOutcome.client_rejected?/1`), which
  # the operator has been told of: the attempts and the next hourly sweeps go
  # on refreshing, and succeed once the app is fixed.
  defp categorize_error(:missing_credentials), do: :permanent
  defp categorize_error(reason) when is_atom(reason), do: categorize_error(Atom.to_string(reason))

  defp categorize_error(reason) when is_binary(reason) do
    cond do
      BreakerOutcome.permanent_credential_error?(reason) -> :permanent
      rate_limited_error?(reason) -> :rate_limited
      true -> :retryable
    end
  end

  defp categorize_error(_reason), do: :retryable

  defp rate_limited_error?(reason) do
    reason_lower = String.downcase(reason)
    Enum.any?(["rate_limited", "too_many_requests", "quota"], &String.contains?(reason_lower, &1))
  end
end
