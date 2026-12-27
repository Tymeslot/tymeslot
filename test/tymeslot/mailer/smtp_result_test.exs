defmodule Tymeslot.Mailer.SMTPResultTest do
  @moduledoc """
  Verifies SMTP classification preserves retry decisions without provider text.
  """

  use ExUnit.Case, async: true

  @moduletag :emails

  alias Tymeslot.Mailer.SMTPResult

  test "enhanced destination statuses are permanent recipient failures" do
    for status <- ["5.1.1", "5.1.2", "5.1.3", "5.1.10", "5.2.1"] do
      reason = {:send, {:permanent_failure, ~c"relay", "550 #{status} rejected secret"}}

      assert SMTPResult.permanent_rejection?(reason)
      assert SMTPResult.classify(reason) == :recipient_rejected
    end
  end

  test "a recipient the adapter refused to send to is a permanent failure" do
    assert SMTPResult.permanent_rejection?(:invalid_recipient)
    assert SMTPResult.classify(:invalid_recipient) == :recipient_rejected
  end

  test "sender, relay and temporary failures remain retryable" do
    reasons = [
      {:invalid_address, "sender@example.com\r\nsecret"},
      {:send, {:permanent_failure, ~c"relay", "553 5.7.1 Sender not permitted secret"}},
      {:send, {:permanent_failure, ~c"relay", "550 Rejected secret"}},
      {:send, {:permanent_failure, ~c"relay", "550 5.1.11 Unrecognized status secret"}},
      {:send, {:temporary_failure, ~c"relay", "450 5.1.1 Temporary secret"}}
    ]

    for reason <- reasons do
      refute SMTPResult.permanent_rejection?(reason)
      assert SMTPResult.classify(reason) == :delivery_failed
    end
  end

  test "a recipient the relay puts off for now is waited for, without the reply's text" do
    reason = {:send, {:temporary_failure, ~c"relay", "452 4.2.2 Mailbox full secret"}}
    assert SMTPResult.classify(reason) == :rate_limited
  end

  test "a recipient refused over their mailbox is told apart from the relay's own refusals" do
    for reply <- ["552 5.2.2 Mailbox full secret", "550 5.1.4 Ambiguous address secret"] do
      reason = {:send, {:permanent_failure, ~c"relay", reply}}

      refute SMTPResult.permanent_rejection?(reason)
      assert SMTPResult.classify(reason) == :recipient_refused
    end
  end

  test "an unknown user a relay names without a status is a refusal of the recipient" do
    for reply <- [
          "550 No such user here",
          "550 <guest@example.com>: User unknown",
          "550-Requested action not taken\r\n550 mailbox not found",
          "550 Unknown recipient guest@example.com",
          "553 sorry, no mailbox here by that name",
          "550 guest@example.com... Recipient does not exist"
        ] do
      reason = {:send, {:permanent_failure, ~c"relay", reply}}

      refute SMTPResult.permanent_rejection?(reason), reply
      assert SMTPResult.classify(reason) == :recipient_refused, reply
    end
  end

  test "a refusal without a status that every message could meet stays the relay's" do
    for reply <- [
          "550 Requested action not taken: mailbox unavailable",
          "550 Sender address rejected: User unknown in virtual mailbox table",
          "550 Sender verify failed: no such user",
          "550 Verification failed for <noreply@example.com>: unknown user",
          "550 relay not permitted for unknown user",
          "553 Authentication required, unknown user",
          "550 Access denied, no such user",
          "550 5.7.1 No such user",
          "554 No such user here",
          "450 User unknown"
        ] do
      reason = {:send, {:permanent_failure, ~c"relay", reply}}
      assert SMTPResult.classify(reason) == :delivery_failed, reply
    end
  end

  test "authentication and TLS requirements have safe operational categories" do
    assert SMTPResult.classify({:retries_exceeded, {:missing_requirement, ~c"relay", :auth}}) ==
             :authentication_failed

    assert SMTPResult.classify({:no_more_hosts, {:permanent_failure, ~c"relay", :auth_failed}}) ==
             :authentication_failed

    assert SMTPResult.classify({:retries_exceeded, {:missing_requirement, ~c"relay", :tls}}) ==
             :tls_required
  end

  test "session opening timeouts remain distinct from possibly sent transactions" do
    assert SMTPResult.classify(
             {:retries_exceeded, {:network_failure, ~c"relay", {:error, :timeout}}}
           ) == :session_timeout

    assert SMTPResult.classify({:send, {:network_failure, ~c"relay", {:error, :timeout}}}) ==
             :ambiguous_timeout

    assert SMTPResult.classify(:timeout) == :ambiguous_timeout
  end

  # No answer about any recipient, so nothing that could be a dead address.
  test "a relay that could not be reached, or was lost, is told apart from its refusals" do
    for reason <- [
          {:retries_exceeded, {:network_failure, ~c"relay", {:error, :econnrefused}}},
          {:retries_exceeded, {:temporary_failure, ~c"relay", "421 4.3.2 Down secret"}},
          {:retries_exceeded, {:permanent_failure, ~c"relay", "550 5.1.1 secret"}},
          {:no_more_hosts, {:permanent_failure, ~c"relay", "554 No service secret"}},
          {:send, {:network_failure, ~c"relay", {:error, :closed}}},
          :invalid_smtp_response
        ] do
      refute SMTPResult.permanent_rejection?(reason)
      assert SMTPResult.classify(reason) == :provider_unavailable, inspect(reason)
    end
  end

  test "unknown responses cannot expose relay replies or credentials" do
    assert SMTPResult.classify({:unexpected, "smtp-user", "smtp-password"}) == :delivery_failed
  end
end
