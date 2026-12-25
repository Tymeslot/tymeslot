defmodule Tymeslot.Emails.DeliveryFailure do
  @moduledoc """
  What a failed send means: whether the address is dead or put off for now,
  whether the email may have gone out after all, or whether it is simply to be
  tried again, and whether it says anything about the provider's health.

  The mail adapters (Postmark, SendGrid, Mailgun, AhaSend, SMTP) share no error
  shape, so each one's is matched here, once, for `Tymeslot.Emails.Delivery`.
  """

  alias Tymeslot.Mailer.SMTPResult

  # Postmark reports an API-level rejection as `{422, %{"ErrorCode" => code}}`.
  # 300 (invalid email address) and 406 (inactive recipient — a prior hard
  # bounce, spam complaint, or manual suppression) can never succeed on retry.
  # Server, auth, and configuration codes are deliberately excluded so genuine
  # operational problems still surface as retryable failures.
  @permanent_rejection_codes [300, 406]

  # Mailgun names the parameter at fault, and `from` is one of them.
  @mailgun_recipient ~r/\b(?:to|cc|bcc)\b['"]? parameter is not a valid address/i

  # AhaSend opens with the recipient whose copy of the message it could not make.
  @ahasend_recipient ~r/\A[^\s:@]+@[^\s:@]+: /

  @type kind :: :permanent | :deferred | :timeout | :transient

  @doc """
  Sorts a failed send's reason: `:permanent` as `permanent_rejection?/1`
  says, `:deferred` for a recipient an SMTP relay put off for now, `:timeout`
  as `timeout_error?/1` says, `:transient` otherwise.
  """
  @spec classify(term()) :: kind()
  def classify(reason) do
    cond do
      permanent_rejection?(reason) -> :permanent
      SMTPResult.recipient_deferred?(reason) -> :deferred
      timeout_error?(reason) -> :timeout
      true -> :transient
    end
  end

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
  Whether the provider, working normally, refused this one message over its
  recipient. Such a refusal must not count towards the breaker that every other
  email shares. It is still retried, a guest's copy excepted
  (`DeliveryOutcome.guest_settled?/1`): only `permanent_rejection?/1` is final.

  Matched on what each provider documents:

    * SendGrid: a 400 whose every error names a `field` under
      `personalizations`, the part of the request that lists the recipients
      (https://www.twilio.com/docs/sendgrid/api-reference/mail-send/errors);
    * Mailgun: a 400 for a recipient parameter that "is not a valid address"
      (https://documentation.mailgun.com/docs/mailgun/user-manual/sending-messages/send-http);
    * AhaSend: a 400 that opens with the recipient's address, for content that
      cannot be filled in for them
      (https://ahasend.com/docs/api-reference/messages/create-message). An
      address it will not send to is a 500 no different from an outage's
      (`recipient_in_doubt?/1`);
    * SMTP: `Tymeslot.Mailer.SMTPResult.recipient_refused?/1`.

  An answer that fits none of these counts as the provider's failure.
  """
  @spec recipient_refusal?(term()) :: boolean()
  def recipient_refusal?({400, %{"errors" => [_error | _rest] = errors}}) do
    Enum.all?(errors, fn
      %{"field" => "personalizations" <> _path} -> true
      _other -> false
    end)
  end

  def recipient_refusal?({400, %{"message" => message}}) when is_binary(message),
    do: message =~ @mailgun_recipient or message =~ @ahasend_recipient

  def recipient_refusal?(reason), do: SMTPResult.recipient_refused?(reason)

  @doc """
  Whether a failure may be about its recipient or about the provider, which the
  answer does not tell: a refusal of this one message for no reason this module
  knows. `:delivery_failed` is what one is reduced to for an owner's own sender.

  Not so for a provider that could not be reached, timed out, refused the
  credentials or said that it is unavailable, nor for a refusal that names its
  recipient (`recipient_refusal?/1`).
  """
  @spec recipient_in_doubt?(term()) :: boolean()
  def recipient_in_doubt?(:delivery_failed), do: true

  def recipient_in_doubt?({status, _body} = reason) when status in [400, 422, 500],
    do: not permanent_rejection?(reason) and not recipient_refusal?(reason)

  def recipient_in_doubt?({:send, {kind, _host, message}} = reason)
      when kind in [:permanent_failure, :temporary_failure] and is_binary(message),
      do: classify(reason) == :transient and not recipient_refusal?(reason)

  def recipient_in_doubt?(_reason), do: false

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
      and retryable. Treated as delivered, an unreachable relay would silently
      swallow every email;
    * an API adapter's transport timeout (`%Finch.TransportError{}`, or
      `%Mint.TransportError{}` from an older client), and a gateway's 504:
      ambiguous, except where Finch says the timeout came while connecting
      (`phase: :connect`). Nothing had been sent by then, so that one is
      retryable;
    * anything else, including other HTTP statuses and transport errors:
      not a timeout, so retryable.

  A reason that only mentions a timeout somewhere in its text is not one.
  """
  @spec timeout_error?(term()) :: boolean()
  def timeout_error?(:timeout), do: true
  def timeout_error?({:send_deadline_exceeded, _deadline_ms}), do: true

  def timeout_error?({:send, {:network_failure, _host, {:error, :timeout}}}), do: true

  def timeout_error?(%Finch.TransportError{reason: :timeout, phase: :connect}), do: false
  def timeout_error?(%Finch.TransportError{reason: :timeout}), do: true
  def timeout_error?(%Mint.TransportError{reason: :timeout}), do: true
  def timeout_error?({504, _body}), do: true
  def timeout_error?(_reason), do: false
end
