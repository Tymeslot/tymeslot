defmodule Tymeslot.Workers.TransactionalEmailDelivery do
  @moduledoc """
  Delivers one email from an Oban worker that calls `Tymeslot.Emails.Delivery`
  directly, and turns the delivery result into that job's outcome.

  `handle_failure/4` is also the policy `Tymeslot.Workers.EmailWorker` calls
  for the same delivery reasons, so a circuit-open provider, a refused OAuth app,
  a rate limit, an owner without a free sending slot and a rejected recipient
  mean the same thing everywhere in the email pipeline rather than being decided
  twice.

  These workers sit outside `Tymeslot.Workers.EmailWorker`, so they inherit
  Oban's default backoff, which exhausts five attempts in roughly ninety
  seconds. The mail circuit breaker stays open for five minutes, so without
  this every attempt would be spent while the provider was known-unavailable
  and the email then discarded for good. Snoozing past the recovery window
  costs no attempt, so it is bounded here by `SnoozePolicy` instead.

  A provider that refuses this deployment's OAuth app sends for no connected
  account until the operator replaces its secret, which takes a person and
  easily a night. The email waits for that as calendar and video work does
  (`SnoozePolicy.wait_for_operator/2`, which counts those waits apart too),
  rather than being lost to a failure neither the owner nor their guests can do
  anything about.

  An owner whose sending slots (`Tymeslot.EmailSending.Connections`) are all
  taken is the ordinary state of a large group meeting's emails, not a failure:
  the job comes back shortly, and keeps doing so for as long as the largest
  fan-out can take. Those waits are counted apart, in the job's `meta`, so
  that they use up none of the patience meant for a provider that is down or
  refusing, nor the other way round.

  Some providers refuse a dead address no differently than they answer in an
  outage (`Tymeslot.Emails.DeliveryFailure.recipient_in_doubt?/1`), and one
  address alone never opens the mail breaker with such an answer. A job that
  met one therefore waits it out itself, for about as long as it would an open
  breaker, in few tries because the address may well be dead, and then gives the
  email up. Those waits are counted apart too.

  Guests are the one kind of recipient a job may have left over once everybody
  else is written to, and somebody else gave their addresses. A job with only
  guests to reach comes back a few times, after waits well over the mail
  breaker's one-minute window, so that dead addresses among them cannot open it
  and hold up everybody's email, and then gives them up. Those waits are counted apart too.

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
  alias Tymeslot.Emails.DeliveryFailure
  alias Tymeslot.Infrastructure.AdminAlerts
  alias Tymeslot.Infrastructure.CircuitBreakerSupervisor
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Jobs.DeliveryClaims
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

  # How long a job waits for one of its owner's sending slots. The largest group
  # meeting has 999 seats, one job each, and Google allows two sends at a time.
  # At the usual 3 to 5 seconds a send that takes 999 * 5 / 2 seconds, about 42
  # minutes; were every send to use its whole 20-second deadline, 2 hours 50.
  #
  # The nth wait is 5n seconds, at most a minute, plus as much again at random:
  # a small group is through within a minute or so, a large one polls gently and
  # never all at once. A job gets a slot by chance, so it needs more waits than
  # its share: simulated with ten workers, the unluckiest of 1,000 jobs waits
  # about 40 times at 5 seconds a send and 125 times at 20. The bound of 240
  # waits, six hours on average and under eight at most, leaves room for a
  # second fan-out behind the first, and still ends.
  # `EmailScheduler.SeatScheduler`'s uniqueness window has to outlast it.
  @slot_wait_step_seconds 5
  @slot_wait_cap_seconds 60
  @max_slot_waits 240
  @slot_waits_key "slot_waits"

  # Seconds before each further try at the guests a job has left.
  @guest_retry_seconds [120, 600, 1_800]
  @guest_retries_key "guest_retries"
  @guests_given_up_reason "Some guests could not be emailed"

  # Seconds before each further try at an email whose failure may be about its
  # address or about the provider: an hour in all. The first is short, for a
  # momentary error in an email somebody is waiting for.
  @doubt_wait_seconds [10, 120, 480, 900, 2_100]
  @doubt_waits_key "doubt_waits"
  @doubt_given_up_reason "Email still refused after the maximum wait"

  @recipient_rejected_reason "Recipient permanently undeliverable"
  @ambiguous_retry "ambiguous_timeout"

  @typedoc "An Oban `perform/1` return value."
  @type outcome :: :ok | failure()

  @typedoc "The `t:outcome/0` of a delivery that failed."
  @type failure ::
          {:error, atom() | String.t()} | {:snooze, pos_integer()} | {:discard, String.t()}

  @doc """
  Returns true for the discard `handle_failure/4` returns for a permanently
  rejected recipient. That discard already raises its own
  `:recipient_email_rejected` alert, so the workers delivering through this
  module declare it an expected outcome
  (`Tymeslot.Infrastructure.ExpectedJobOutcome`).
  """
  @spec recipient_rejected?(term()) :: boolean()
  def recipient_rejected?(reason), do: reason == @recipient_rejected_reason

  @doc """
  Returns true for the discard `wait_out_doubt/3` ends in. It raises no alert of
  its own, so it is an outcome to record.
  """
  @spec given_up?(term()) :: boolean()
  def given_up?(reason), do: reason == @doubt_given_up_reason

  @doc """
  Delivers `email` for `job`, logging `failure_message` with `metadata` when
  the failure is one an ordinary retry can still fix.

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
        handle_failure(reason, failure_message, job, metadata)
    end
  end

  @doc """
  Runs `fun`, the sending work of `job`, so that a send in it that timed out
  after the message may have been handed over is retried once, never more: a
  rare duplicate is preferred over a lost email, at most one extra copy.

  The first such timeout comes back from `Tymeslot.Emails.Delivery` as
  `{:error, {:ambiguous, reason}}` for the job to retry, and is recorded on the
  job as it happens, so the record stands even if the run then crashes; every
  later run assumes such a send delivered. The record is per job, not per copy:
  once one copy has had its retry, an ambiguous timeout on another copy of the
  same job is assumed delivered. Copies a handler claims (`DeliveryClaims`) are
  kept once sent or assumed sent, so none of them goes out again whatever
  happens after.
  """
  @spec retrying_ambiguous_timeout_once(Oban.Job.t(), (-> result)) :: result when result: term()
  def retrying_ambiguous_timeout_once(%Oban.Job{} = job, fun) do
    policy =
      if DeliveryClaims.recall(job.id, @ambiguous_retry), do: :assume_delivered, else: :retry_once

    {result, _ambiguous?} =
      Delivery.with_ambiguous_timeouts(policy, fun,
        on_ambiguous: fn -> record_ambiguous_retry(job) end
      )

    result
  end

  defp record_ambiguous_retry(%Oban.Job{id: job_id, args: args}) do
    _kept = DeliveryClaims.remember(job_id, @ambiguous_retry, "retried")

    Logger.warning("Email job retrying a send that may have gone out; it will not retry it again",
      action: args["action"],
      job_id: job_id
    )
  end

  @doc """
  Translates a `Tymeslot.Emails.Delivery` failure `reason` into the Oban outcome
  for it: snooze past a provider-side "come back later" signal, until the
  operator has fixed a refused OAuth app or until the owner has a free sending
  slot, or before trying the guests who are left again, discard a permanently
  rejected recipient, wait out a failure that may be the recipient's or the
  provider's (`wait_out_doubt/3`), or fall back to an ordinary retry.
  `failure_message` is only used for those last two cases, where it also heads the masked reason
  stored with the job (`LogFormat.job_error/2`); `metadata` is logged.

  `job` bounds the snooze loops by how often it has run
  (`provider_executions/1`), waits for the operator, for a slot, for guests and
  in doubt excepted: those have bounds of their own, and are recorded on the job.
  """
  @spec handle_failure(term(), String.t(), Oban.Job.t(), keyword()) :: failure()
  def handle_failure(reason, failure_message, job, metadata \\ [])

  def handle_failure(:circuit_open, _failure_message, job, metadata) do
    executions = provider_executions(job)
    metadata = Keyword.put(metadata, :executions, executions)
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

  def handle_failure(:oauth_client_rejected, _failure_message, job, metadata) do
    case SnoozePolicy.wait_for_operator(job) do
      {:snooze, snooze_seconds} ->
        Logger.warning(
          "OAuth app refused by the provider, email waits for the operator to fix it",
          Keyword.put(metadata, :snooze_seconds, snooze_seconds)
        )

        {:snooze, snooze_seconds}

      :exhausted ->
        Logger.error("OAuth app still refused after the maximum wait, failing the job", metadata)
        {:error, "OAuth app still refused by the provider after the maximum wait"}
    end
  end

  def handle_failure(:rate_limited, _failure_message, job, metadata) do
    executions = provider_executions(job)
    metadata = Keyword.put(metadata, :executions, executions)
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

  def handle_failure(:no_free_slot, _failure_message, job, metadata) do
    wait = slot_waits(job) + 1
    base_seconds = min(@slot_wait_cap_seconds, @slot_wait_step_seconds * wait)

    case SnoozePolicy.snooze_or_exhaust(wait,
           max_snoozes: @max_slot_waits + 1,
           base_seconds: base_seconds,
           jitter_seconds: base_seconds
         ) do
      {:snooze, snooze_seconds} ->
        Logger.debug(
          "No free sending slot for this owner, waiting for one",
          Keyword.merge(metadata, snooze_seconds: snooze_seconds, slot_waits: wait)
        )

        recorded_wait(job, @slot_waits_key, wait, snooze_seconds, "No free sending slot")

      :exhausted ->
        Logger.error(
          "No free sending slot after the maximum number of waits, failing the job",
          Keyword.put(metadata, :max_slot_waits, @max_slot_waits)
        )

        {:error, "No free sending slot after the maximum wait"}
    end
  end

  def handle_failure({:guest_emails_failed, count}, _failure_message, job, metadata) do
    retries = waits(job, @guest_retries_key)
    metadata = Keyword.put(metadata, :guests, count)

    case Enum.at(@guest_retry_seconds, retries) do
      nil ->
        Logger.error("Guest emails still failing after the last retry, giving them up", metadata)
        {:discard, @guests_given_up_reason}

      seconds ->
        Logger.warning(
          "Guest emails failed, trying those guests again later",
          Keyword.put(metadata, :snooze_seconds, seconds)
        )

        recorded_wait(
          job,
          @guest_retries_key,
          retries + 1,
          seconds,
          "#{count} guest email(s) failed"
        )
    end
  end

  def handle_failure({:recipient_rejected, rejection}, _failure_message, _job, metadata) do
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

  def handle_failure(reason, failure_message, job, metadata) do
    Logger.error(failure_message, Keyword.put(metadata, :reason, LogFormat.reason(reason)))
    error = LogFormat.job_error(failure_message, reason)

    if DeliveryFailure.recipient_in_doubt?(reason),
      do: wait_out_doubt(error, job, metadata),
      else: {:error, error}
  end

  @doc """
  The outcome for a job whose email failed with `error` in a way that may be
  about its recipient or about the provider: another try later, five times over
  about an hour, then a discard. A wait that cannot be recorded is an ordinary
  retry with `error`.
  """
  @spec wait_out_doubt(atom() | String.t(), Oban.Job.t(), keyword()) :: failure()
  def wait_out_doubt(error, %Oban.Job{} = job, metadata \\ []) do
    waited = waits(job, @doubt_waits_key)

    case Enum.at(@doubt_wait_seconds, waited) do
      nil ->
        Logger.error("Email still refused after the last wait, giving it up", metadata)
        {:discard, @doubt_given_up_reason}

      seconds ->
        Logger.warning(
          "Email refused by its recipient or a failing provider, trying again later",
          Keyword.put(metadata, :snooze_seconds, seconds)
        )

        recorded_wait(job, @doubt_waits_key, waited + 1, seconds, error)
    end
  end

  # A wait that cannot be recorded would not count towards its bound, so the
  # job spends an ordinary attempt on it instead.
  defp recorded_wait(job, key, wait, snooze_seconds, failure) do
    case Oban.update_job(job, &%{meta: Map.put(&1.meta, key, wait)}) do
      {:ok, _job} ->
        {:snooze, snooze_seconds}

      {:error, reason} ->
        Logger.warning("Failed to record a wait of an email job",
          wait: key,
          reason: LogFormat.reason(reason)
        )

        {:error, failure}
    end
  end

  defp slot_waits(job), do: waits(job, @slot_waits_key)

  defp waits(%Oban.Job{meta: meta}, key) do
    case meta do
      %{^key => waits} when is_integer(waits) and waits > 0 -> waits
      _none -> 0
    end
  end

  @doc """
  How often `job` has run (`SnoozePolicy.executions/1`), leaving out the waits
  bounded here on their own: the count to bound a wait for the provider by.
  """
  @spec provider_executions(Oban.Job.t()) :: pos_integer()
  def provider_executions(%Oban.Job{} = job) do
    waited =
      waits(job, @slot_waits_key) + waits(job, @guest_retries_key) + waits(job, @doubt_waits_key)

    # A wait recorded by a run that then died never became a snooze, so it is
    # not among the executions; the floor keeps this run counted.
    max(1, SnoozePolicy.executions(job) - waited)
  end

  # `Delivery` attaches the masked recipients to the provider's reason, which
  # does not reliably name the refused address itself; a rejection raised
  # anywhere else carries the bare reason.
  defp split_rejection(%{reason: reason, recipients_masked: recipients}, metadata),
    do: {reason, Keyword.put(metadata, :recipients_masked, recipients)}

  defp split_rejection(reason, metadata), do: {reason, metadata}
end
