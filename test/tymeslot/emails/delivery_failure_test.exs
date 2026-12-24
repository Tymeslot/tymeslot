defmodule Tymeslot.Emails.DeliveryFailureTest do
  use ExUnit.Case, async: true

  @moduletag :emails

  alias Tymeslot.Emails.DeliveryFailure

  describe "permanent_rejection?/1" do
    test "recognises the Postmark codes for a dead address" do
      assert DeliveryFailure.permanent_rejection?({422, %{"ErrorCode" => 406}})
      assert DeliveryFailure.permanent_rejection?({422, %{"ErrorCode" => 300}})
    end

    test "recognises the tuple deliver/1 returns, so it can be applied at either layer" do
      assert DeliveryFailure.permanent_rejection?(
               {:recipient_rejected, {422, %{"ErrorCode" => 406}}}
             )
    end

    test "leaves operational provider errors retryable" do
      refute DeliveryFailure.permanent_rejection?({422, %{"ErrorCode" => 10}})
      refute DeliveryFailure.permanent_rejection?({500, %{"ErrorCode" => 406}})
      refute DeliveryFailure.permanent_rejection?(:econnrefused)
      refute DeliveryFailure.permanent_rejection?({422, %{}})
    end
  end

  describe "permanent_rejection?/1 for SMTP replies" do
    test "recognises an enhanced status code describing the address itself" do
      for code <- ["5.1.1", "5.1.2", "5.1.3", "5.1.10", "5.2.1"] do
        reply = "550 #{code} <guest@example.com>: rejected\r\n"

        assert DeliveryFailure.permanent_rejection?(
                 {:send, {:permanent_failure, ~c"host", reply}}
               ),
               code
      end
    end

    test "does not treat relay policy or sender rejections as a dead recipient" do
      refute DeliveryFailure.permanent_rejection?(
               {:send, {:permanent_failure, ~c"host", "554 5.7.1 Relay access denied\r\n"}}
             )

      refute DeliveryFailure.permanent_rejection?(
               {:send, {:permanent_failure, ~c"host", "553 5.7.1 Sender address rejected\r\n"}}
             )

      refute DeliveryFailure.permanent_rejection?(
               {:send, {:permanent_failure, ~c"host", "550 mailbox unavailable\r\n"}}
             )
    end

    test "does not treat a failed login as a dead recipient" do
      refute DeliveryFailure.permanent_rejection?(
               {:no_more_hosts, {:permanent_failure, ~c"host", :auth_failed}}
             )
    end
  end

  describe "timeout_error?/1" do
    test "recognises a bare :timeout atom" do
      assert DeliveryFailure.timeout_error?(:timeout)
    end

    # A reason is judged by its shape; one that merely mentions a timeout in
    # its text (a provider's error body, say) is retried, not assumed sent.
    test "does not treat a reason that only mentions a timeout as one" do
      refute DeliveryFailure.timeout_error?("connection Timeout while sending")
      refute DeliveryFailure.timeout_error?({422, %{"Message" => "Request timeout"}})
    end

    test "recognises an API adapter's transport timeout and a gateway timeout" do
      assert DeliveryFailure.timeout_error?(%Mint.TransportError{reason: :timeout})
      assert DeliveryFailure.timeout_error?({504, "Gateway Timeout"})
    end

    test "recognises Finch's transport timeout, connect or receive alike" do
      assert DeliveryFailure.timeout_error?(%Finch.TransportError{reason: :timeout})
    end

    # gen_smtp reports a lost connection alike for MAIL FROM, RCPT TO and
    # DATA, so it cannot say whether anything was sent: retried, as a
    # duplicate is preferred to a loss.
    test "retries a connection gen_smtp lost after the session opened" do
      refute DeliveryFailure.timeout_error?(
               {:send, {:network_failure, ~c"host", {:error, :closed}}}
             )
    end

    test "retries other transport errors and HTTP statuses" do
      refute DeliveryFailure.timeout_error?(%Mint.TransportError{reason: :closed})
      refute DeliveryFailure.timeout_error?({503, "Service Unavailable"})
    end

    test "recognises a timeout gen_smtp reports mid-transaction, when the message may have left" do
      assert DeliveryFailure.timeout_error?(
               {:send, {:network_failure, ~c"host", {:error, :timeout}}}
             )
    end

    test "recognises the send deadline being exceeded" do
      assert DeliveryFailure.timeout_error?({:send_deadline_exceeded, 20_000})
    end

    # Opening the session happens before any message data is sent, so a
    # timeout there means the email certainly did not leave. Reporting it as
    # delivered silently dropped every email behind a firewalled relay.
    test "does not treat a timeout while opening the session as possibly delivered" do
      refute DeliveryFailure.timeout_error?(
               {:retries_exceeded, {:network_failure, ~c"10.255.255.1", {:error, :timeout}}}
             )

      refute DeliveryFailure.timeout_error?(
               {:no_more_hosts, {:permanent_failure, ~c"host", "421 timeout"}}
             )
    end

    test "does not classify unrelated failures as timeouts" do
      refute DeliveryFailure.timeout_error?(:econnrefused)
      refute DeliveryFailure.timeout_error?("550 mailbox unavailable")
      refute DeliveryFailure.timeout_error?({:permanent_failure, ~c"host", ~c"rejected"})
    end
  end
end
