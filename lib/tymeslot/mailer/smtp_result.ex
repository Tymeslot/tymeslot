defmodule Tymeslot.Mailer.SMTPResult do
  @moduledoc """
  Interprets SMTP outcomes without returning relay replies or account secrets.

  Enhanced status codes identify permanent destination failures. A generic
  550/553 can instead reject the sender or relay permission, so it must remain
  retryable rather than suppressing every recipient of a misconfigured account.
  """

  @permanent_recipient ~r/\b5\.1\.(1|2|3|10)\b|\b5\.2\.1\b/

  # The statuses of RFC 3463 that can only be about the recipient's address or
  # mailbox. Codes that also refuse a sender, which every message would meet,
  # are left out: x.1.7 and x.1.8 by definition, and the catch-alls x.1.0 and
  # x.2.0, along with codes outside the standard such as Microsoft 365's
  # "5.2.252 SendAsDenied". A 421 closes the session whatever status it carries.
  @deferred_recipient ~r/\A4(?!21)\d\d[ -]4\.(?:1\.(?:[1-6]|10)|2\.[1-4])\b/
  @refused_recipient ~r/\A5\d\d[ -]5\.(?:1\.(?:[1-6]|10)|2\.[1-4])\b/

  @type failure ::
          :recipient_rejected
          | :recipient_refused
          | :rate_limited
          | :authentication_failed
          | :tls_required
          | :session_timeout
          | :ambiguous_timeout
          | :delivery_failed

  @doc """
  Whether a raw SMTP transaction permanently rejected its destination, or
  `Tymeslot.Mailer.SMTPAdapter` refused to send to it at all.
  """
  @spec permanent_rejection?(term()) :: boolean()
  def permanent_rejection?(:invalid_recipient), do: true

  def permanent_rejection?({:send, {:permanent_failure, _host, message}})
      when is_binary(message),
      do: message =~ @permanent_recipient

  def permanent_rejection?(_reason), do: false

  @doc """
  Whether the relay put off this recipient alone (a full mailbox, one receiving
  too fast): it may be taken later, and says nothing about the relay.
  """
  @spec recipient_deferred?(term()) :: boolean()
  def recipient_deferred?({:send, {:temporary_failure, _host, message}})
      when is_binary(message),
      do: message =~ @deferred_recipient

  def recipient_deferred?(_reason), do: false

  @doc """
  Whether the relay refused this recipient alone. Wider than
  `permanent_rejection?/1`: a mailbox that is full or takes no message of this
  size may still take another.
  """
  @spec recipient_refused?(term()) :: boolean()
  def recipient_refused?({:send, {:permanent_failure, _host, message}})
      when is_binary(message),
      do: message =~ @refused_recipient

  def recipient_refused?(_reason), do: false

  @doc """
  Reduces an SMTP error to a safe category, preserving delivery ambiguity. A
  recipient put off for now is `:rate_limited`: a wait, not a failure. One the
  relay refused over its mailbox without that being final
  (`recipient_refused?/1`) is `:recipient_refused`: tried again, and no sign of
  trouble with the relay or the account.
  """
  @spec classify(term()) :: failure()
  def classify({:retries_exceeded, {:missing_requirement, _host, :auth}}),
    do: :authentication_failed

  def classify({:no_more_hosts, {:permanent_failure, _host, :auth_failed}}),
    do: :authentication_failed

  def classify({:retries_exceeded, {:missing_requirement, _host, :tls}}),
    do: :tls_required

  def classify({:retries_exceeded, {:network_failure, _host, {:error, :timeout}}}),
    do: :session_timeout

  def classify({:send, {:network_failure, _host, {:error, :timeout}}}),
    do: :ambiguous_timeout

  def classify(:timeout), do: :ambiguous_timeout

  def classify(reason) do
    cond do
      permanent_rejection?(reason) -> :recipient_rejected
      recipient_deferred?(reason) -> :rate_limited
      recipient_refused?(reason) -> :recipient_refused
      true -> :delivery_failed
    end
  end
end
