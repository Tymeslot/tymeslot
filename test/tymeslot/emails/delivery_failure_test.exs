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

  describe "recipient_refusal?/1" do
    test "recognises an answer about the recipient, in each provider's shape" do
      for reason <- [
            sendgrid(["personalizations.0.to.0.email"]),
            sendgrid(["personalizations.0.to.0.email", "personalizations.0.cc.0.email"]),
            {400,
             %{"message" => "'to' parameter is not a valid address. please check documentation"}},
            {400,
             %{"message" => "guest@example.com: the message could not be rendered: unknown"}},
            {:send, {:permanent_failure, "host", "552 5.2.2 Mailbox full\r\n"}},
            {:send, {:permanent_failure, "host", "550-5.1.6 Mailbox has moved\r\n"}}
          ] do
        assert DeliveryFailure.recipient_refusal?(reason), inspect(reason)
      end
    end

    test "leaves an answer about the sender, the account or the provider to the breaker" do
      for reason <- [
            sendgrid(["from.email"]),
            sendgrid(["personalizations.0.to.0.email", "from.email"]),
            sendgrid([nil]),
            {400, %{"errors" => []}},
            {400,
             %{"message" => "'from' parameter is not a valid address. please check documentation"}},
            {400, %{"message" => "invalid request body"}},
            {401, %{"errors" => [%{"field" => nil, "message" => "Unauthorized"}]}},
            {403, %{"message" => "Sending from domain 'example.com' is paused."}},
            {500, %{"message" => "failed to queue messages"}},
            {422, %{"ErrorCode" => 412}},
            {:send, {:permanent_failure, "host", "550 5.1.0 Sender rejected\r\n"}},
            {:send, {:permanent_failure, "host", "553 5.1.8 Sender domain not found\r\n"}},
            {:send, {:permanent_failure, "host", "554 5.2.0 SendAsDenied\r\n"}},
            {:send, {:permanent_failure, "host", "554 5.2.252 SendAsDenied\r\n"}},
            {:send, {:permanent_failure, "host", "554 5.7.1 Relay access denied\r\n"}}
          ] do
        refute DeliveryFailure.recipient_refusal?(reason), inspect(reason)
      end
    end
  end

  describe "recipient_in_doubt?/1" do
    test "is true for an answer that may be about the recipient or the provider" do
      for reason <- [
            {500, %{"message" => "failed to queue messages"}},
            {422, %{"ErrorCode" => 405}},
            {:send, {:temporary_failure, "smtp.example.com", "451 4.7.1 Try again later"}},
            :delivery_failed
          ] do
        assert DeliveryFailure.recipient_in_doubt?(reason), inspect(reason)
      end
    end

    test "is false once the answer tells which of the two it is about" do
      for reason <- [
            {422, %{"ErrorCode" => 406}},
            {400, %{"message" => "'to' parameter is not a valid address"}},
            {:send, {:permanent_failure, "smtp.example.com", "552 5.2.2 Mailbox full"}},
            {401, %{}},
            {503, %{}},
            {504, %{}},
            {:retries_exceeded, {:network_failure, "smtp.example.com", {:error, :econnrefused}}},
            :provider_unavailable,
            :econnrefused
          ] do
        refute DeliveryFailure.recipient_in_doubt?(reason), inspect(reason)
      end
    end
  end

  describe "classify/1" do
    test "a recipient put off for now is deferred" do
      for reply <- ["452 4.2.2 Mailbox full\r\n", "450-4.2.1 Receiving too fast\r\n450 4.2.1 x"] do
        assert DeliveryFailure.classify({:send, {:temporary_failure, "host", reply}}) == :deferred
      end
    end

    # Each could be met by every email, so an outage would pass unnoticed.
    test "any other temporary reply is the relay's own" do
      for reply <- [
            "421 4.2.1 Closing connection\r\n",
            "450 4.1.0 Sender address deferred\r\n",
            "451 4.1.8 Sender domain not found\r\n",
            "451 4.3.0 Local problem, see 4.2.2\r\n",
            "451 4.7.1 Greylisted\r\n",
            "450 Mailbox busy\r\n"
          ] do
        assert DeliveryFailure.classify({:send, {:temporary_failure, "host", reply}}) ==
                 :transient,
               reply
      end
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
      assert DeliveryFailure.timeout_error?(%Finch.TransportError{reason: :timeout})
      assert DeliveryFailure.timeout_error?({504, "Gateway Timeout"})
    end

    test "recognises Finch's timeout once the request may have been sent" do
      assert DeliveryFailure.timeout_error?(%Finch.TransportError{reason: :timeout, phase: nil})
    end

    test "does not treat Finch's timeout while connecting as possibly delivered" do
      refute DeliveryFailure.timeout_error?(%Finch.TransportError{
               reason: :timeout,
               phase: :connect
             })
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
      refute DeliveryFailure.timeout_error?(%Finch.TransportError{reason: :closed})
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

  defp sendgrid(fields),
    do: {400, %{"errors" => Enum.map(fields, &%{"field" => &1, "message" => "Not valid."})}}
end
