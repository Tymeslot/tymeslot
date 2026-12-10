defmodule Tymeslot.Workers.TransactionalEmailDelivery do
  @moduledoc """
  Delivers one email from an Oban worker that calls `Tymeslot.Emails.Delivery`
  directly, and turns the delivery result into that job's outcome.

  `handle_failure/3` is also the policy `Tymeslot.Workers.EmailWorker` calls
  for the same three delivery reasons, so a circuit-open provider, a rate
  limit, and a rejected recipient mean the same thing everywhere in the email
  pipeline rather than being decided twice.

  These workers sit outside `Tymeslot.Workers.EmailWorker`, so they inherit
  Oban's default backoff, which exhausts five attempts in roughly ninety
  seconds. The mail circuit breaker stays open for five minutes, so without
  this every attempt would be spent while the provider was known-unavailable
  and the email then discarded for good. Snoozing past the recovery window
  costs no attempt, so it is bounded here by `SnoozePolicy` instead.

  A permanently rejected recipient is discarded for the matching reason: no
  number of retries can reach a dead address, and exhausting the attempts
  would record every failed attempt as an error for what is a recipient
  problem, not an outage. The discard is reported to `AdminAlerts` directly
  instead, since a discard is never recorded by error tracking (it emits
  `job:stop`, not `job:exception`) and a dead recipient — a host's payouts restricted, a
  dispute opened — is exactly the kind of silence an operator needs to know
  about.
  """

  require Logger

  alias Tymeslot.Emails.Delivery
  alias Tymeslot.Infrastructure.AdminAlerts
  alias Tymeslot.Infrastructure.CircuitBreakerSupervisor
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Workers.SnoozePolicy

  @circuit_open_jitter_seconds 30
  # Matches `EmailWorker`'s cap for the same reason: the ceiling the
  # per-execution formula below converges on.
  @rate_limited_snooze_seconds 300

  # Bounds how many times a job may snooze past an open breaker or a rate
  # limit before it is let fail normally. 12 snoozes at the ~5 minute mail
  # breaker recovery window is roughly an hour — long enough to ride out a
  # transient provider blip without letting a permanently broken mailer
  # (bad credentials, a revoked API key) snooze silently forever.
  @circuit_open_max_snoozes 12
  @rate_limited_max_snoozes 10

  @recipient_rejected_reason "Recipient permanently undeliverable"

  @typedoc "An Oban `perform/1` return value."
  @type outcome :: :ok | failure()

  @typedoc "The `t:outcome/0` of a delivery that failed."
  @type failure :: {:error, term()} | {:snooze, pos_integer()} | {:discard, String.t()}

  @doc """
  Returns true for the discard `handle_failure/3` returns for a permanently
  rejected recipient. That discard already raises its own
  `:recipient_email_rejected` alert, so the workers delivering through this
  module declare it an expected outcome
  (`Tymeslot.Infrastructure.ExpectedJobOutcome`).
  """
  @spec recipient_rejected?(term()) :: boolean()
  def recipient_rejected?(reason), do: reason == @recipient_rejected_reason

  @doc """
  Delivers `email` for `job`, logging `failure_message` with `metadata` when
  the failure is one an ordinary retry can still fix.

  The job is what bounds the snooze loops: its execution count, snoozes
  included (`SnoozePolicy.executions/1`), is taken here so that no caller can
  leave it out and snooze for ever.

  `delivery_options` are passed to `Tymeslot.Emails.Delivery.deliver/2`.
  A scheduling worker supplies its resolved, credential-free `:sender`; callers
  without an explicit sender retain platform delivery. Render the email with
  the same sender so its From identity agrees with the selected transport.
  """
  @spec deliver(Swoosh.Email.t(), Oban.Job.t(), String.t(), keyword(), keyword()) :: outcome()
  def deliver(email, %Oban.Job{} = job, failure_message, metadata \\ [], delivery_options \\ []) do
    case Delivery.within_job(job, fn -> Delivery.deliver(email, delivery_options) end) do
      {:ok, _result} ->
        :ok

      {:error, reason} ->
        handle_failure(
          reason,
          failure_message,
          Keyword.put(metadata, :executions, SnoozePolicy.executions(job))
        )
    end
  end

  @doc """
  Translates a `Tymeslot.Emails.Delivery` failure `reason` into the Oban
  outcome for it: snooze past a provider-side "come back later" signal,
  discard a permanently rejected recipient, or fall back to an ordinary
  retry. `failure_message` is only used for that last, generic case.

  For `:circuit_open` and `:rate_limited`, `metadata` must include
  `:executions` (how many times Oban has run the job, snoozes included, from
  `SnoozePolicy.executions/1`): it bounds the snooze loops and scales the
  `:rate_limited` snooze the same way `EmailWorker` does. Passing
  `job.attempt` in its place leaves both loops unbounded, since a snooze does
  not advance `attempt` from Oban 2.24 on.
  """
  @spec handle_failure(term(), String.t(), keyword()) :: failure()
  def handle_failure(:circuit_open, _failure_message, metadata) do
    executions = Keyword.fetch!(metadata, :executions)
    base_seconds = CircuitBreakerSupervisor.email_breaker_recovery_seconds()

    case SnoozePolicy.snooze_or_exhaust(executions,
           max_snoozes: @circuit_open_max_snoozes,
           base_seconds: base_seconds,
           jitter_seconds: @circuit_open_jitter_seconds
         ) do
      {:snooze, snooze_seconds} ->
        Logger.warning(
          "Email circuit breaker open, snoozing past the recovery window",
          Keyword.put(metadata, :snooze_seconds, snooze_seconds)
        )

        {:snooze, snooze_seconds}

      :exhausted ->
        Logger.error(
          "Email circuit breaker still open after the maximum number of snoozes, failing the job",
          Keyword.put(metadata, :max_snoozes, @circuit_open_max_snoozes)
        )

        {:error, "Email circuit breaker did not recover after the maximum wait"}
    end
  end

  def handle_failure(:rate_limited, _failure_message, metadata) do
    executions = Keyword.fetch!(metadata, :executions)
    base_seconds = min(@rate_limited_snooze_seconds, 60 * executions)

    case SnoozePolicy.snooze_or_exhaust(executions,
           max_snoozes: @rate_limited_max_snoozes,
           base_seconds: base_seconds
         ) do
      {:snooze, snooze_seconds} ->
        Logger.warning(
          "Email service rate limited, snoozing",
          Keyword.put(metadata, :snooze_seconds, snooze_seconds)
        )

        {:snooze, snooze_seconds}

      :exhausted ->
        Logger.error(
          "Email service still rate limited after the maximum number of snoozes, failing the job",
          Keyword.put(metadata, :max_snoozes, @rate_limited_max_snoozes)
        )

        {:error, "Email service still rate limited after the maximum wait"}
    end
  end

  def handle_failure({:recipient_rejected, rejection}, _failure_message, metadata) do
    {reason, metadata} = split_rejection(rejection, metadata)

    Logger.warning(
      "Recipient permanently undeliverable, discarding job",
      Keyword.put(metadata, :reason, LogFormat.reason(reason))
    )

    AdminAlerts.report(:recipient_email_rejected,
      summary: "Recipient permanently undeliverable, email discarded",
      reason: reason,
      context: Map.new(metadata)
    )

    {:discard, @recipient_rejected_reason}
  end

  def handle_failure(reason, failure_message, metadata) do
    Logger.error(failure_message, Keyword.put(metadata, :reason, LogFormat.reason(reason)))
    {:error, reason}
  end

  # `Delivery` attaches the masked recipients to the provider's reason, which
  # does not reliably name the refused address itself; a rejection raised
  # anywhere else carries the bare reason.
  defp split_rejection(%{reason: reason, recipients_masked: recipients}, metadata),
    do: {reason, Keyword.put(metadata, :recipients_masked, recipients)}

  defp split_rejection(reason, metadata), do: {reason, metadata}
end
