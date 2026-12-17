defmodule Tymeslot.Workers.DataRetentionWorker do
  @moduledoc """
  Cross-domain Oban worker that prunes old data across several unrelated
  domains on a shared schedule.

  Cleans up:
  1. Outgoing webhook delivery logs (60 days retention)
  2. Incoming Stripe webhook events (90 days retention)
  3. Slack delivery logs (60 days retention)
  4. Telegram delivery logs (60 days retention)
  5. Analytics page-view events (90 days retention)
  6. Hourly calendar availability refusal counters (30 days retention)
  7. Abandoned Telegram setup stubs (own minute-scale TTL, not a day count)
  8. Analytics visitor-hash salts (each kept only for its own UTC day)
  9. Abandoned sign-ups: accounts still unverified 30 days after sign-up
     that are not admins, with the email address and sign-up IP they hold
  10. Financial records past their statutory retention period (years, counted
      from the end of the financial year; see
      `Tymeslot.FinancialRetention`)
  11. Integration OAuth flows past their one-hour expiry, with the PKCE
      verifiers they hold
  12. Slack OAuth installs never finished by picking a channel, a day after
      they were started, with the workspace bot token they hold
  13. What invitees gave on meetings and polls that ended two years ago,
      and the invitees of draft polls last saved before then,
      anonymised rather than deleted (see `Tymeslot.InviteeData`)
  14. Requests for a poll voting link never confirmed within the link's
      lifetime (48 hours, not a day count), with the name and email they hold
  15. Extra available times on dates that have passed (see
      `Tymeslot.Availability.ExtraAvailability`)
  16. Bookings that expired or were disowned without ever being verified, a
      day after their verification deadline (not a day count), deleted with
      the name, email and answers they hold (see
      `Tymeslot.Meetings.EmailVerification.prune_unverified/1`)
  17. Seat holds (what a booker gave while paying for a seat), 30 days
      after they converted or lapsed; a hold still held is never pruned
      by age (see `Tymeslot.Meetings.SeatHolds.prune_settled/1`)
  18. The record of which addresses each account was charged to email about
      each calendar event, 395 days after it was made (see
      `Tymeslot.AccountLimits.SendingBudget.prune_records/1`)
  19. Abuse reports, a year after they were made (see
      `Tymeslot.AbuseReports.prune_older_than/1`)

  Ensures the database doesn't grow indefinitely by removing
  old records based on configured retention periods.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [period: 3600]

  require Logger

  alias Tymeslot.AbuseReports
  alias Tymeslot.AccountLimits.SendingBudget
  alias Tymeslot.Analytics
  alias Tymeslot.Auth.AccountDeletion
  alias Tymeslot.Availability.ExtraAvailability
  alias Tymeslot.Clock
  alias Tymeslot.FinancialRetention
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.HealthCheck.AvailabilityRefusalQueries
  alias Tymeslot.Integrations.Shared.OAuth.PendingFlow
  alias Tymeslot.InviteeData
  alias Tymeslot.Meetings.EmailVerification
  alias Tymeslot.Meetings.SeatHolds
  alias Tymeslot.MeetingTypes.OfferedTimes
  alias Tymeslot.Payments.Webhooks.StripeEventQueries
  alias Tymeslot.Polls
  alias Tymeslot.Slack
  alias Tymeslot.Telegram
  alias Tymeslot.Webhooks.WebhookQueries

  @retention Application.compile_env(:tymeslot, :payments, [])[:retention] || []

  # Each entry drives one `run_cleanup/2` pass: which args key overrides the
  # retention window, which `@retention` key and literal back it up, and
  # which prune function (always `(days) -> {deleted_count, nil}`) to call,
  # held as `{module, function}` rather than a capture: a capture in a module
  # attribute is evaluated at compile time and makes every pruning module a
  # compile-time dependency of this worker.
  @retention_jobs [
    %{
      name: "webhook delivery",
      args_key: "retention_days",
      config_key: :outgoing_webhook_days,
      default_days: 60,
      prune: {WebhookQueries, :cleanup_old_deliveries}
    },
    %{
      name: "Stripe webhook event",
      args_key: "stripe_event_retention_days",
      config_key: :stripe_event_days,
      default_days: 90,
      prune: {__MODULE__, :prune_incoming_webhook_events}
    },
    %{
      name: "Slack delivery",
      args_key: "slack_delivery_retention_days",
      config_key: :outgoing_webhook_days,
      default_days: 60,
      prune: {Slack, :prune_deliveries}
    },
    %{
      name: "Telegram delivery",
      args_key: "telegram_delivery_retention_days",
      config_key: :outgoing_webhook_days,
      default_days: 60,
      prune: {Telegram, :prune_deliveries}
    },
    %{
      name: "analytics event",
      args_key: "analytics_event_retention_days",
      config_key: :analytics_event_days,
      default_days: 90,
      prune: {Analytics, :prune_events}
    },
    %{
      name: "availability refusal",
      args_key: "availability_refusal_retention_days",
      config_key: :availability_refusal_days,
      default_days: 30,
      prune: {AvailabilityRefusalQueries, :prune_older_than}
    },
    %{
      name: "unverified account",
      args_key: "unverified_account_retention_days",
      config_key: :unverified_account_days,
      default_days: 30,
      prune: {AccountDeletion, :purge_unverified_accounts}
    },
    %{
      name: "invitee data",
      args_key: "invitee_data_retention_days",
      config_key: :invitee_data_days,
      default_days: 730,
      prune: {InviteeData, :anonymise_expired}
    },
    %{
      name: "seat hold",
      args_key: "seat_hold_retention_days",
      config_key: :seat_hold_days,
      default_days: 30,
      prune: {SeatHolds, :prune_settled}
    },
    %{
      name: "sending budget record",
      args_key: "sending_budget_record_retention_days",
      config_key: :sending_budget_record_days,
      default_days: 395,
      prune: {SendingBudget, :prune_records}
    },
    %{
      name: "abuse report",
      args_key: "abuse_report_retention_days",
      config_key: :abuse_report_days,
      default_days: 365,
      prune: {AbuseReports, :prune_older_than}
    }
  ]

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    # Nullify payloads on incoming Stripe events past the payload retention window
    nullify_stale_payloads(args)

    prune_orphaned_telegram_stubs()

    prune_unconfirmed_poll_participants()

    prune_past_extra_availability()

    EmailVerification.prune_unverified()

    prune_past_offered_times()

    prune_orphaned_slack_stubs()

    prune_expired_analytics_salts()

    prune_expired_oauth_flows()

    purge_expired_financial_records()

    Enum.each(@retention_jobs, &run_cleanup(&1, args))

    :ok
  end

  @doc false
  # Public only so `@retention_jobs` can name it as
  # `{__MODULE__, :prune_incoming_webhook_events}`; not part of the worker's
  # external API.
  @spec prune_incoming_webhook_events(integer()) :: {non_neg_integer(), nil}
  def prune_incoming_webhook_events(days) do
    cutoff_date = DateTime.add(DateTime.utc_now(), -days, :day)
    StripeEventQueries.delete_before(cutoff_date)
  end

  defp run_cleanup(
         %{
           name: name,
           args_key: args_key,
           config_key: config_key,
           default_days: default_days,
           prune: {module, function}
         },
         args
       ) do
    retention_days =
      Map.get(args, args_key) ||
        @retention[config_key] ||
        default_days

    Logger.info("Starting retention cleanup", job: name, retention_days: retention_days)

    {count, _rows} = apply(module, function, [retention_days])

    Logger.info("Retention cleanup completed",
      job: name,
      deleted_count: count,
      retention_days: retention_days
    )
  end

  # Deliberately not a `@retention_jobs` entry: those take a retention window
  # in whole days, while an abandoned link-flow stub expires after minutes and
  # owns its own TTL in `TelegramQueries`.
  defp prune_orphaned_telegram_stubs do
    case Telegram.prune_orphaned_stubs() do
      {count, _rows} when count > 0 ->
        Logger.info("Pruned abandoned Telegram setup stubs", deleted_count: count)

      {0, _rows} ->
        Logger.debug("No abandoned Telegram setup stubs to prune")
    end
  end

  # Not a `@retention_jobs` entry: an unconfirmed participant's lifetime is
  # their link's, counted in hours from their first request.
  defp prune_unconfirmed_poll_participants do
    {count, _rows} = Polls.prune_unconfirmed_participants()
    Logger.info("Pruned unconfirmed poll participants", deleted_count: count)
  end

  # Not a `@retention_jobs` entry: an extra available time lasts until its
  # date has passed everywhere, so yesterday's UTC date is the cutoff and a
  # time still today in some timezone is never removed.
  defp prune_past_extra_availability do
    {count, _rows} = ExtraAvailability.prune_past(Date.add(Clock.utc_today(), -1))
    Logger.info("Pruned past extra available times", deleted_count: count)
  end

  # Not a `@retention_jobs` entry either: an offered time is an instant, so
  # one that has started can no longer be booked and goes at once.
  defp prune_past_offered_times do
    {count, _rows} = OfferedTimes.prune_past(Clock.utc_now())
    Logger.info("Pruned past offered times", deleted_count: count)
  end

  # Not a `@retention_jobs` entry: an unfinished install has a fixed one-day
  # window, not a configurable retention.
  defp prune_orphaned_slack_stubs do
    {count, _rows} = Slack.prune_orphaned_stubs()
    Logger.info("Pruned unfinished Slack OAuth installs", deleted_count: count)
  end

  # Deliberately not a `@retention_jobs` entry either: a salt's lifetime is its
  # own UTC day, not a configurable window, because keeping it any longer keeps
  # that day's visitor hashes recomputable.
  defp prune_expired_analytics_salts do
    {count, _rows} = Analytics.prune_expired_salts()
    Logger.info("Pruned expired analytics salts", deleted_count: count)
  end

  # Not a `@retention_jobs` entry: a flow carries its own expiry, an hour after
  # it starts, and nothing is gained by keeping a spent or abandoned verifier.
  defp prune_expired_oauth_flows do
    {count, _rows} = PendingFlow.prune_expired()
    Logger.info("Pruned expired integration OAuth flows", deleted_count: count)
  end

  # Not a `@retention_jobs` entry: the statutory period is counted in years
  # from the end of a financial year, not as a rolling window of days, and it
  # is fixed by law rather than tunable per run.
  defp purge_expired_financial_records do
    case FinancialRetention.purge_expired() do
      {:ok, counts} ->
        Logger.info("Purged financial records past their retention period", Map.to_list(counts))

      {:error, reason} ->
        Logger.error("Failed to purge financial records past their retention period",
          reason: LogFormat.reason(reason)
        )
    end
  end

  defp nullify_stale_payloads(args) do
    retention_days =
      Map.get(args, "payload_retention_days") ||
        @retention[:payload_days] ||
        30

    cutoff_date = DateTime.add(DateTime.utc_now(), -retention_days, :day)

    case StripeEventQueries.clear_payloads_before(cutoff_date) do
      {count, _nil} when count > 0 ->
        Logger.info("Nullified stale webhook payloads",
          count: count,
          retention_days: retention_days
        )

      {0, _nil} ->
        Logger.debug("No stale webhook payloads to nullify")
    end
  end
end
