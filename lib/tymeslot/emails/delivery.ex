defmodule Tymeslot.Emails.Delivery do
  @moduledoc """
  Email delivery infrastructure — sender selection, circuit breakers, and validation.

  `Tymeslot.Emails.EmailService` builds a `Swoosh.Email` and delegates to
  `deliver/2`. A resolved scheduling sender selects the owner's own transport,
  their SMTP server or their connected account; other messages use the
  configured platform mailer.

  Only an email job sends: `deliver/2` refuses an email sent anywhere but
  inside `within_job/2`, which each email worker wraps its work in (see
  `Tymeslot.Emails.DeliveryOutsideJobError` for why). What a refusal does is
  `config :tymeslot, :email_delivery_outside_job`: `:raise` (the default),
  or `:report`, which reports the error and sends the email anyway.
  """

  require Logger

  alias Tymeslot.AppEnv
  alias Tymeslot.Emails.DeliveryFailure
  alias Tymeslot.Emails.DeliveryOutsideJobError
  alias Tymeslot.Emails.Shared.Sanitise
  alias Tymeslot.EmailSending

  alias Tymeslot.EmailSending.{
    Breakers,
    Connections,
    Credentials,
    DeliveryStatus,
    Sender,
    Transport
  }

  alias Tymeslot.Infrastructure.CircuitBreaker
  alias Tymeslot.Infrastructure.CircuitBreakerSupervisor
  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.Infrastructure.Logging.EmailMasker
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Mailer
  alias Tymeslot.Security.RateLimit

  # gen_smtp waits a fixed 20 minutes for each reply once connected, and Oban
  # workers kill a job that outlives their own budget from the outside,
  # where neither the breaker nor the retry policy sees it. Bounding each send
  # here, inside the breaker, turns a hung relay into an ordinary timeout;
  # `EmailWorker` sizes its budget from this deadline. It must stay above
  # `Tymeslot.Mailer.SMTPAdapter`'s 15-second session deadline, which is what
  # reports a relay that hung before any message data was sent as retryable.
  @default_send_deadline_ms 20_000
  @ambiguous_policy {__MODULE__, :ambiguous_timeouts}
  @email_job {__MODULE__, :email_job}
  @ambiguous_seen {__MODULE__, :ambiguous_timeout_seen}
  @doubt_counted {__MODULE__, :recipient_in_doubt_counted}
  @doubt_met {__MODULE__, :recipient_in_doubt_met}

  @doc """
  Delivers an email using the configured mailer, wrapped in a circuit breaker.

  Retries are delegated to Oban (a single retry authority) rather than retried
  here — re-sending the same message on a flaky transport is what produces
  duplicate emails. A timeout that may have come after the message was handed
  over is treated as delivered for the same reason (see
  `DeliveryFailure.timeout_error?/1`). Display names and the subject are
  stripped of control characters before the adapter sees them.

  Returns `{:error, {:recipient_rejected, %{reason: reason, recipients_masked: masked}}}`
  when the provider rejects the address permanently; callers should give up
  rather than retry. `masked` lists the message's recipients, masked, because
  the provider's reason does not reliably name the address it refused.

  `breaker:` names the circuit breaker to deliver through, the application's
  email breaker by default; tests pass their own so that no other delivery
  can change the counts they assert on.

  `sender:` selects a resolved scheduling identity. A custom sender uses its own
  configuration-revision breaker and rechecks credentials before connecting.
  Scheduling and test sends share a per-owner connection cap on each node;
  contention returns `{:error, :no_free_slot}` before the breaker is reached,
  while `{:error, :rate_limited}` is a refusal by the provider, which the
  breaker ignores. An outage met while loading a connected account's token
  returns `{:error, :circuit_open}`, as an outage of its mail service does, and
  a provider that refuses this deployment's OAuth app
  `{:error, :oauth_client_rejected}`.
  It never falls back to another identity on failure. Omitting the option or
  passing a platform sender retains the platform mailer path.

  Some providers answer for a dead address as they do in an outage
  (`DeliveryFailure.recipient_in_doubt?/1`). Such an answer counts towards the
  breaker once per address within the breaker's window, so one dead mailbox
  cannot open it, however many emails it is due. An outage still does: it fails
  other addresses too, and a provider that cannot be reached counts every time.

  `recipient: :guest` says that somebody else gave the address, which may well
  be dead, and one job can write to many of them. Of the guests' copies one run
  of a job sends, only the first such answer can count, and it too counts once
  per address within the window.
  """
  @spec deliver(Swoosh.Email.t(), keyword()) :: {:ok, any()} | {:error, any()}
  def deliver(email, opts \\ []) do
    email = sanitise_headers(email)

    with :ok <- check_text_body(email),
         :ok <- check_email_job() do
      Logger.debug("Delivering email via Mailer", recipient_domains: recipient_domains(email))

      email
      |> deliver_selected(Keyword.get(opts, :sender), opts)
      |> note_doubt(opts[:recipient])
    end
  end

  # A guest's copy is left out: a job retries those on a schedule of their own.
  defp note_doubt({:error, reason} = result, nil) do
    if DeliveryFailure.recipient_in_doubt?(reason), do: Process.put(@doubt_met, true)
    result
  end

  defp note_doubt(result, _recipient), do: result

  defp deliver_selected(email, %Sender{kind: :custom_sender} = sender, opts) do
    with :ok <- check_sender_identity(email, sender) do
      Connections.with_owner(
        sender.owner_id,
        fn ->
          case EmailSending.delivery_credentials(sender) do
            {:ok, credentials} ->
              sender
              |> Breakers.call(
                fn ->
                  result = Transport.deliver_classified(email, credentials)
                  EmailSending.record_delivery_outcome(sender, result)
                  user_delivery_result(result, email)
                end,
                classify: classifier(email, Breakers.name(sender), opts)
              )
              |> delivery_result()

            {:error, reason} = error ->
              EmailSending.record_delivery_outcome(sender, error)
              credentials_refusal(reason)
          end
        end,
        sender.method
      )
    end
  end

  defp deliver_selected(email, nil, opts), do: deliver_platform(email, opts)
  defp deliver_selected(email, %Sender{kind: :platform}, opts), do: deliver_platform(email, opts)
  defp deliver_selected(_email, _invalid_sender, _opts), do: {:error, :invalid_sender}

  # Without a token nothing can be sent, so an outage of the provider's sign-in
  # is waited out as one of its mail service is, spending no attempt.
  defp credentials_refusal(reason)
       when reason in [:provider_unavailable, :connection_unavailable] do
    Logger.warning("Sending account's credentials unavailable for now, email held back",
      reason: reason
    )

    {:error, :circuit_open}
  end

  defp credentials_refusal(reason), do: {:error, reason}

  defp check_sender_identity(%Swoosh.Email{from: from}, sender) do
    # Header cleanup canonicalizes whitespace in an otherwise valid saved name.
    # Credentials still require the exact raw snapshot to match the settings row.
    expected = {Sanitise.sanitize_for_header(sender.from_name), sender.from_address}
    if from == expected, do: :ok, else: {:error, :invalid_sender}
  end

  defp deliver_platform(email, opts) do
    breaker = Keyword.get_lazy(opts, :breaker, &CircuitBreakerSupervisor.email_breaker_name/0)

    breaker
    |> CircuitBreaker.call(
      fn -> email |> deliver_within_deadline() |> handle_delivery_result(email) end,
      classify: classifier(email, breaker, opts)
    )
    |> delivery_result()
  end

  defp user_delivery_result({:error, :ambiguous_timeout}, email),
    do: handle_delivery_error(:timeout, email, :ambiguous_timeout)

  defp user_delivery_result({:error, :recipient_rejected}, email),
    do: handle_delivery_error(:permanent, email, :recipient_rejected)

  # Recorded for the owner by now. To the job it is one more rate limit to wait
  # out, and the provider that answered it is working.
  defp user_delivery_result({:error, :sending_limit_reached}, _email),
    do: {:error, :rate_limited}

  defp user_delivery_result(result, email), do: handle_delivery_result(result, email)

  # `CircuitBreaker.call/3` is typed for every breaker's results, but the
  # delivery function only ever returns `{:ok, _}` or `{:error, _}`, and so
  # does a refusal from an open circuit.
  defp delivery_result({:ok, _receipt} = result), do: result
  defp delivery_result({:error, _reason} = result), do: result

  @doc """
  Runs `fun` as the work of the email job `job`, so that every `deliver/2`
  it makes is allowed to send. Every worker that sends email wraps its work
  in this, in the process that sends: a send from a task the job spawns is
  refused, since the mark does not follow it.
  """
  @spec within_job(Oban.Job.t(), (-> result)) :: result when result: term()
  def within_job(%Oban.Job{id: job_id}, fun), do: marked({:job, job_id}, fun)

  @doc """
  Whether a send of the current job run failed in a way that may be about its
  recipient or about the provider (`DeliveryFailure.recipient_in_doubt?/1`),
  guests' copies aside.

  Asked inside `within_job/2`, by the worker deciding when to retry
  (`Tymeslot.Workers.TransactionalEmailDelivery.wait_out_doubt/3`): the handlers
  in between replace the provider's reason with a message of their own.
  """
  @spec recipient_in_doubt?() :: boolean()
  def recipient_in_doubt?, do: Process.get(@doubt_met, false)

  @doc """
  Runs `fun` with sends allowed outside an email job. For dev tooling that
  sends a sample email on request, and for tests that exercise a send
  directly; application code schedules its email instead.
  """
  @spec allow_outside_job((-> result)) :: result when result: term()
  def allow_outside_job(fun), do: marked(:allowed_outside_job, fun)

  defp marked(mark, fun) do
    previous = Process.put(@email_job, mark)
    forget_doubts()

    try do
      fun.()
    after
      forget_doubts()
      if previous, do: Process.put(@email_job, previous), else: Process.delete(@email_job)
    end
  end

  defp forget_doubts do
    Process.delete(@doubt_counted)
    Process.delete(@doubt_met)
  end

  defp check_email_job do
    if Process.get(@email_job), do: :ok, else: refuse_outside_job()
  end

  defp refuse_outside_job do
    case AppEnv.get_env(:tymeslot, :email_delivery_outside_job, :raise) do
      :report ->
        ErrorTracking.report_error(%DeliveryOutsideJobError{}, nil)

      :raise ->
        raise DeliveryOutsideJobError
    end
  end

  @doc """
  Runs `fun` with `policy` for ambiguous timeouts in every `deliver/2` it
  makes, and returns `{result, ambiguous?}`: `fun`'s result, and whether a
  delivery in it hit an ambiguous timeout.

  `:retry_once` reports such a timeout as `{:error, {:ambiguous, reason}}`
  so the caller retries it, which only a caller that records the retry can
  bound; `:assume_delivered` reports it as `{:ok, :assumed_delivered}`, the
  default outside this function.

  `on_ambiguous:` is called once, at the first ambiguous timeout under
  `:retry_once`, before that delivery returns: the caller records the retry
  there, so the record stands even if something later in `fun` crashes.
  """
  @spec with_ambiguous_timeouts(:retry_once | :assume_delivered, (-> result), keyword()) ::
          {result, boolean()}
        when result: term()
  def with_ambiguous_timeouts(policy, fun, opts \\ [])
      when policy in [:retry_once, :assume_delivered] do
    Process.put(@ambiguous_policy, {policy, Keyword.get(opts, :on_ambiguous)})
    Process.delete(@ambiguous_seen)

    try do
      result = fun.()
      {result, Process.get(@ambiguous_seen, false)}
    after
      Process.delete(@ambiguous_policy)
      Process.delete(@ambiguous_seen)
    end
  end

  # What the breaker hears of a delivery, judged in the process that sends.
  defp classifier(email, breaker, opts) do
    case Keyword.get(opts, :recipient) do
      :guest -> &classify_guest_outcome(&1, email, breaker)
      nil -> &classify_addressed_outcome(&1, email, breaker)
    end
  end

  defp classify_addressed_outcome({:error, reason} = result, email, breaker) do
    if DeliveryFailure.recipient_in_doubt?(reason) and counted_already?(email, breaker),
      do: :ignore,
      else: classify_outcome(result)
  end

  defp classify_addressed_outcome(result, _email, _breaker), do: classify_outcome(result)

  # Whether a failure in doubt was counted for the email's recipients within
  # the breaker's window, counting this one when none was. Kept per node, as the
  # breaker is.
  defp counted_already?(email, breaker) do
    window_ms = CircuitBreakerSupervisor.email_breaker_config().time_window
    match?({:deny, _wait_ms}, RateLimit.hit(doubt_key(email, breaker), window_ms, 1))
  end

  defp doubt_key(email, breaker) do
    addresses =
      (email.to ++ email.cc ++ email.bcc)
      |> Enum.map(fn {_name, address} -> String.downcase(address) end)
      |> Enum.sort()

    "email_recipient_in_doubt:#{inspect({breaker, addresses})}"
  end

  # The run is marked even when the address was counted before: a job retried
  # within the window would otherwise count its next dead guest each time.
  defp classify_guest_outcome({:error, reason} = result, email, breaker) do
    if DeliveryFailure.recipient_in_doubt?(reason) and
         (Process.put(@doubt_counted, true) || counted_already?(email, breaker)),
       do: :ignore,
       else: classify_outcome(result)
  end

  defp classify_guest_outcome(result, _email, _breaker), do: classify_outcome(result)

  # `BreakerOutcome`'s default classifier only recognises a narrow set of
  # transport/HTTP error shapes; Tymeslot supports several mail adapters
  # (Postmark, SendGrid, Mailgun, AhaSend, SMTP) whose error reasons don't
  # share one shape (Postmark's is a bare `{status, body}`, not the
  # `{:http_error, status, body}` tuple the default classifier looks for).
  # `handle_delivery_error/2` has already sorted every failure with
  # `DeliveryFailure.classify/1` before it gets here, so that triage is reused
  # instead of guessing again from the raw reason.
  defp classify_outcome({:error, {:recipient_rejected, _reason}}), do: :ignore
  # The same refusal `DeliveryFailure.recipient_refusal?/1` finds in a raw
  # reason, already reduced to a category for an owner's own sender.
  defp classify_outcome({:error, :recipient_refused}), do: :ignore
  # An answer from a working provider: one mailbox sending too fast, or a token
  # the next attempt replaces. Opening the breaker would hold back, for
  # minutes, email that a retry can deliver in seconds.
  defp classify_outcome({:error, :rate_limited}), do: :ignore
  defp classify_outcome({:error, :access_token_rejected}), do: :ignore

  defp classify_outcome({:error, reason}),
    do: if(DeliveryFailure.recipient_refusal?(reason), do: :ignore, else: :failure)

  # An ambiguous timeout is reported to the caller as `:assumed_delivered` or,
  # under `with_ambiguous_timeouts(:retry_once, _)`, as `{:error, {:ambiguous, _}}`
  # (see `handle_delivery_error/3` below), but either way it is evidence the
  # provider is unhealthy — a hung connection is the common shape of an
  # SMTP/API outage, so it must count as a breaker failure or the breaker
  # never opens for it.
  defp classify_outcome({:ok, :assumed_delivered}), do: :failure
  defp classify_outcome(_other), do: :success

  # The adapter runs in its own process so the deadline can stop it: the
  # socket belongs to that process and closes with it. Unlinked, so an
  # adapter crash comes back here as an exit to re-raise rather than killing
  # the caller before the breaker has seen it.
  defp deliver_within_deadline(email) do
    deadline_ms = send_deadline_ms()
    task = Tasks.async_nolink(Tymeslot.TaskSupervisor, fn -> Mailer.deliver(email) end)

    case Task.yield(task, deadline_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} ->
        result

      {:exit, {exception, stacktrace}} when is_exception(exception) ->
        reraise exception, stacktrace

      {:exit, reason} ->
        exit(reason)

      nil ->
        {:error, {:send_deadline_exceeded, deadline_ms}}
    end
  end

  @doc "The transport deadline for one email, excluding best-effort status persistence."
  @spec send_deadline_ms() :: pos_integer()
  def send_deadline_ms do
    AppEnv.get_env(:tymeslot, :email_send_deadline_ms, @default_send_deadline_ms)
  end

  @doc """
  The worker budget for one email: loading the sender's credentials, which may
  refresh a connected account's token, one transport attempt, and its bounded
  status write.
  """
  @spec send_budget_ms() :: pos_integer()
  def send_budget_ms,
    do: Credentials.budget_ms() + send_deadline_ms() + DeliveryStatus.write_deadline_ms()

  # AhaSend answers 202 Accepted with a body its adapter cannot always parse,
  # which reaches here as an error: the provider has taken the message.
  defp handle_delivery_result({:error, {202, _body}}, email) do
    Logger.info("Email accepted by the provider", recipient_domains: recipient_domains(email))
    {:ok, :accepted}
  end

  defp handle_delivery_result({:ok, _receipt} = result, email) do
    Logger.info("Email delivered successfully", recipient_domains: recipient_domains(email))

    result
  end

  defp handle_delivery_result({:error, reason}, email), do: handle_delivery_error(email, reason)

  defp handle_delivery_error(email, reason),
    do: handle_delivery_error(DeliveryFailure.classify(reason), email, reason)

  # The provider has permanently rejected the address. Reported to the caller
  # as an error, but `BreakerOutcome.classify/1` leaves the breaker untouched
  # for it: a handful of suppressed addresses must not open a breaker that
  # blocks *all* outbound mail.
  defp handle_delivery_error(:permanent, email, reason) do
    Logger.warning("Email permanently undeliverable — recipient rejected by the provider",
      recipient_domains: recipient_domains(email),
      reason: LogFormat.reason(reason)
    )

    {:error,
     {:recipient_rejected, %{reason: reason, recipients_masked: masked_recipients(email)}}}
  end

  # The relay put this recipient off for now and takes everybody else's email.
  # To the job it is one more rate limit: waited out, for longer than its
  # attempts would last, and nothing the breaker should hear of.
  defp handle_delivery_error(:deferred, email, reason) do
    Logger.warning("Email put off by the recipient's mailbox for now",
      recipient_domains: recipient_domains(email),
      reason: LogFormat.reason(reason)
    )

    {:error, :rate_limited}
  end

  # A timeout after the message may have been handed over is ambiguous: the
  # provider has quite possibly accepted it, and only the client gave up
  # waiting. Retrying every such timeout duplicates mail; assuming every one
  # delivered loses mail behind a provider that never took it. A caller that
  # can bound the retry (an email job, which records that it already retried
  # once) asks for one retry through `with_ambiguous_timeouts/2`; everyone
  # else assumes delivery, as before.
  defp handle_delivery_error(:timeout, email, reason) do
    case Process.get(@ambiguous_policy) do
      {:retry_once, on_ambiguous} ->
        note_ambiguous(on_ambiguous)

        Logger.warning("Email delivery timed out and may have been sent; retrying it once",
          recipient_domains: recipient_domains(email),
          reason: LogFormat.reason(reason)
        )

        {:error, {:ambiguous, reason}}

      _assume_delivered ->
        Logger.warning("Email delivery timed out; assuming delivered to avoid duplicate sends",
          recipient_domains: recipient_domains(email),
          reason: LogFormat.reason(reason)
        )

        {:ok, :assumed_delivered}
    end
  end

  defp handle_delivery_error(:transient, email, reason) do
    Logger.error("Failed to deliver email",
      recipient_domains: recipient_domains(email),
      reason: LogFormat.reason(reason)
    )

    {:error, reason}
  end

  defp note_ambiguous(on_ambiguous) do
    unless Process.get(@ambiguous_seen, false) do
      Process.put(@ambiguous_seen, true)
      if is_function(on_ambiguous, 0), do: on_ambiguous.()
    end
  end

  @doc """
  The email circuit breaker's configuration, for a worker that delivers email
  through a breaker of its own and should trip on the same terms.
  """
  @spec email_breaker_config() :: map()
  defdelegate email_breaker_config, to: CircuitBreakerSupervisor

  @doc """
  How long the email circuit breaker stays open before it probes the
  provider again, so a worker that must outwait an open circuit can snooze
  for that long instead of repeating the number.
  """
  @spec email_breaker_recovery_seconds() :: pos_integer()
  defdelegate email_breaker_recovery_seconds, to: CircuitBreakerSupervisor

  @doc """
  True while the email circuit breaker would refuse a delivery made now (see
  `Tymeslot.Infrastructure.CircuitBreaker.refusing?/1`). Reads the state
  without changing it, so a caller can skip work that only makes sense if
  the email can go out.
  """
  @spec email_breaker_refusing?() :: boolean()
  def email_breaker_refusing?,
    do: CircuitBreaker.refusing?(CircuitBreakerSupervisor.email_breaker_name())

  @doc "See `Tymeslot.Emails.DeliveryFailure.permanent_rejection?/1`."
  @spec permanent_rejection?(term()) :: boolean()
  defdelegate permanent_rejection?(reason), to: DeliveryFailure

  @doc """
  `email` as `deliver/2` hands it to the adapter: every display name and the
  subject stripped of control characters, everything else (addresses,
  bodies, private data) as it was.

  Header values reach the adapter's header encoding as they are, so a CR or
  LF in a display name or subject (an attendee's name, a meeting title) is
  replaced here, once, rather than by each template remembering to.
  """
  @spec sanitise_headers(Swoosh.Email.t()) :: Swoosh.Email.t()
  def sanitise_headers(%Swoosh.Email{} = email) do
    %{
      email
      | subject: Sanitise.sanitize_for_header(email.subject),
        from: clean_address(email.from),
        reply_to: clean_address(email.reply_to),
        to: Enum.map(email.to, &clean_address/1),
        cc: Enum.map(email.cc, &clean_address/1),
        bcc: Enum.map(email.bcc, &clean_address/1)
    }
  end

  defp clean_address({name, address}) when is_binary(name),
    do: {Sanitise.sanitize_for_header(name), address}

  defp clean_address(address), do: address

  defp check_text_body(%Swoosh.Email{text_body: body, subject: subject}) when body in [nil, ""] do
    Logger.error("Refusing to deliver email without a plain-text body")

    {:error, {:missing_text_body, subject}}
  end

  defp check_text_body(%Swoosh.Email{}), do: :ok

  # Where a message went, without saying to whom: these lines are written for
  # every email, and the recipients are mostly invitees without an account.
  # The domain is enough to tell a provider-wide problem from one mailbox's.
  defp recipient_domains(%Swoosh.Email{to: to, cc: cc, bcc: bcc}) do
    (to ++ cc ++ bcc)
    |> Enum.map(&recipient_domain/1)
    |> Enum.uniq()
  end

  defp recipient_domain({_name, address}) when is_binary(address) do
    case String.split(address, "@") do
      [_local, domain] -> String.downcase(domain)
      _malformed -> "invalid"
    end
  end

  defp recipient_domain(_recipient), do: "invalid"

  # Who a rejected message was for, masked: unlike `recipient_domains/1` this
  # is written only on a permanent rejection, where the operator has to know
  # which address to look up in the provider's suppression list.
  defp masked_recipients(%Swoosh.Email{to: to, cc: cc, bcc: bcc}) do
    (to ++ cc ++ bcc)
    |> Enum.map(fn
      {_name, address} when is_binary(address) -> EmailMasker.mask_email(address) || "invalid"
      _recipient -> "invalid"
    end)
    |> Enum.uniq()
    |> Enum.join(", ")
  end
end
