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
  alias Tymeslot.Mailer.SMTPResult

  # Postmark reports an API-level rejection as `{422, %{"ErrorCode" => code}}`.
  # 300 (invalid email address) and 406 (inactive recipient — a prior hard
  # bounce, spam complaint, or manual suppression) can never succeed on retry.
  # Server, auth, and configuration codes are deliberately excluded so genuine
  # operational problems still surface as retryable failures.
  @permanent_rejection_codes [300, 406]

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

  @doc """
  Delivers an email using the configured mailer, wrapped in a circuit breaker.

  Retries are delegated to Oban (a single retry authority) rather than retried
  here — re-sending the same message on a flaky transport is what produces
  duplicate emails. A timeout that may have come after the message was
  handed over is treated as delivered for the same reason (see
  `timeout_error?/1`). Display names and the subject are stripped of control
  characters before the adapter sees them.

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
  breaker ignores.
  It never falls back to another identity on failure. Omitting the option or
  passing a platform sender retains the platform mailer path.
  """
  @spec deliver(Swoosh.Email.t(), keyword()) :: {:ok, any()} | {:error, any()}
  def deliver(email, opts \\ []) do
    email = sanitise_headers(email)

    with :ok <- check_text_body(email),
         :ok <- check_email_job() do
      Logger.debug("Delivering email via Mailer", recipient_domains: recipient_domains(email))

      deliver_selected(email, Keyword.get(opts, :sender), opts)
    end
  end

  defp deliver_selected(email, %Sender{kind: :custom_sender} = sender, _opts) do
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
                classify: &classify_outcome/1
              )
              |> delivery_result()

            {:error, _reason} = error ->
              EmailSending.record_delivery_outcome(sender, error)
              error
          end
        end,
        sender.method
      )
    end
  end

  defp deliver_selected(email, nil, opts), do: deliver_platform(email, opts)
  defp deliver_selected(email, %Sender{kind: :platform}, opts), do: deliver_platform(email, opts)
  defp deliver_selected(_email, _invalid_sender, _opts), do: {:error, :invalid_sender}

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
      classify: &classify_outcome/1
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
  Runs `fun` with sends allowed outside an email job. For dev tooling that
  sends a sample email on request, and for tests that exercise a send
  directly; application code schedules its email instead.
  """
  @spec allow_outside_job((-> result)) :: result when result: term()
  def allow_outside_job(fun), do: marked(:allowed_outside_job, fun)

  defp marked(mark, fun) do
    previous = Process.put(@email_job, mark)

    try do
      fun.()
    after
      if previous, do: Process.put(@email_job, previous), else: Process.delete(@email_job)
    end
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

  # `BreakerOutcome`'s default classifier only recognises a narrow set of
  # transport/HTTP error shapes; Tymeslot supports several mail adapters
  # (Postmark, SendGrid, Mailgun, AhaSend, SMTP) whose error reasons don't
  # share one shape (Postmark's is a bare `{status, body}`, not the
  # `{:http_error, status, body}` tuple the default classifier looks for).
  # `handle_delivery_error/2` already sorts every failure into permanent/timeout/transient
  # via `classify/1` before it gets here, so that triage is reused directly
  # instead of guessing again from the raw reason.
  defp classify_outcome({:error, {:recipient_rejected, _reason}}), do: :ignore
  # An answer from a working provider: one mailbox sending too fast, or a token
  # the next attempt replaces. Opening the breaker would hold back, for
  # minutes, email that a retry can deliver in seconds.
  defp classify_outcome({:error, :rate_limited}), do: :ignore
  defp classify_outcome({:error, :access_token_rejected}), do: :ignore
  defp classify_outcome({:error, _reason}), do: :failure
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
    do: handle_delivery_error(classify(reason), email, reason)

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

  defp classify(reason) do
    cond do
      permanent_rejection?(reason) -> :permanent
      timeout_error?(reason) -> :timeout
      true -> :transient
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

  @doc """
  Returns true when a delivery error reason is a permanent recipient rejection.

  A permanent rejection means the address itself is undeliverable — an invalid
  address, or one the provider has suppressed after a hard bounce or spam
  complaint. No number of retries can succeed, so callers should stop rather
  than back off.

  Accepts both the raw provider reason and the `{:recipient_rejected, reason}`
  tuple `deliver/1` returns, so it can be applied at either layer.
  """
  @spec permanent_rejection?(term()) :: boolean()
  def permanent_rejection?({422, %{"ErrorCode" => code}})
      when code in @permanent_rejection_codes,
      do: true

  def permanent_rejection?({:recipient_rejected, _reason}), do: true

  def permanent_rejection?(reason), do: SMTPResult.permanent_rejection?(reason)

  @doc """
  Returns true when a delivery error reason is a timeout that may have come
  after the message was handed over, so the email may have gone out.

  Each adapter's shape is matched explicitly:

    * our own send deadline (`{:send_deadline_exceeded, _}`) and a bare
      `:timeout`: the adapter was mid-send, ambiguous;
    * gen_smtp timing out after the session opened
      (`{:send, {:network_failure, _host, {:error, :timeout}}}`): ambiguous.
      A connection it lost there (`{:error, :closed}`) is not: gen_smtp
      reports it alike for MAIL FROM, RCPT TO and DATA, so it cannot say
      whether anything was sent, and a duplicate is preferred to a loss;
    * gen_smtp failing while opening the session (`{:retries_exceeded, _}`,
      `{:no_more_hosts, _}`): before any message data, so certainly not sent,
      and retryable. Treating it as delivered is how an unreachable relay
      once silently swallowed every email;
    * an API adapter's transport timeout (`%Finch.TransportError{}`, or
      `%Mint.TransportError{}` from an older client), and a gateway's 504:
      ambiguous. Finch wraps a connect timeout and a receive timeout in the
      same struct, with nothing saying which phase failed, so a connect
      timeout cannot be told apart and is treated as ambiguous too: under
      the bounded retry it gets one more attempt;
    * anything else, including other HTTP statuses and transport errors:
      not a timeout, so retryable.

  A reason that only mentions a timeout somewhere in its text is not one.
  """
  @spec timeout_error?(term()) :: boolean()
  def timeout_error?(:timeout), do: true
  def timeout_error?({:send_deadline_exceeded, _deadline_ms}), do: true

  def timeout_error?({:send, {:network_failure, _host, {:error, :timeout}}}), do: true

  def timeout_error?(%Finch.TransportError{reason: :timeout}), do: true
  def timeout_error?(%Mint.TransportError{reason: :timeout}), do: true
  def timeout_error?({504, _body}), do: true
  def timeout_error?(_reason), do: false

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
