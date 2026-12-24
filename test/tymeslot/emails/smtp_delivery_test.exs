defmodule Tymeslot.Emails.SMTPDeliveryTest do
  @moduledoc """
  Delivers through `Tymeslot.Mailer.SMTPAdapter` with the configuration
  `Tymeslot.Mailer.SMTPConfig` builds, against a scripted relay.

  Every defect this guards was invisible with the adapter mocked: gen_smtp's
  error shapes decide whether a failure is retried, reported delivered, or
  held against the circuit breaker, and only a real session produces them.
  """

  # async: false — the mailer configuration and the send deadline are global.
  # The circuit breaker is not: each test delivers through its own, so a
  # delivery elsewhere in the suite cannot add to the counts asserted here.
  use ExUnit.Case, async: false

  @moduletag :emails
  @moduletag :mailer
  @moduletag :integration
  @moduletag sync: :app_env

  import ExUnit.CaptureLog
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Test.DirectEmailSends

  alias Swoosh.Email
  alias Tymeslot.Emails.Delivery
  alias Tymeslot.Infrastructure.CircuitBreaker
  alias Tymeslot.Infrastructure.CircuitBreakerSupervisor
  alias Tymeslot.Mailer.SMTPConfig
  alias Tymeslot.Test.FakeSmtpRelay

  # Exercises sends directly rather than through the job that makes them.
  setup :allow_direct_sends

  setup do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    breaker = :"smtp_delivery_test_breaker_#{System.unique_integer([:positive])}"

    start_supervised!(
      {CircuitBreaker, name: breaker, config: CircuitBreakerSupervisor.email_breaker_config()}
    )

    %{breaker: breaker}
  end

  describe "a working relay" do
    test "delivers the message over an authenticated session", %{breaker: breaker} do
      relay = FakeSmtpRelay.start()
      use_relay(relay)

      assert {:ok, _receipt} = Delivery.deliver(email("Booking confirmed"), breaker: breaker)
      assert_receive {:smtp_relay, {:auth, _mechanism}}
      assert_receive {:smtp_relay, {:message, data}}
      assert data =~ "Subject: Booking confirmed"
    end

    test "delivers without logging in when no credentials are configured", %{breaker: breaker} do
      relay = FakeSmtpRelay.start()
      use_relay(relay, username: nil, password: nil)

      assert {:ok, _receipt} = Delivery.deliver(email("Unauthenticated relay"), breaker: breaker)
      assert_receive {:smtp_relay, {:message, data}}
      assert data =~ "Subject: Unauthenticated relay"
      refute_received {:smtp_relay, {:auth, _mechanism}}
    end
  end

  describe "a rejected login" do
    # With `auth: :if_available` gen_smtp shrugged off the 535 and sent the
    # message unauthenticated, so the operator saw the relay's 530 on MAIL
    # FROM instead of an authentication failure.
    test "fails as an authentication error without attempting the message", %{breaker: breaker} do
      relay = FakeSmtpRelay.start(auth: :reject)
      use_relay(relay)

      assert {:error, {:no_more_hosts, {:permanent_failure, _host, :auth_failed}}} =
               Delivery.deliver(email("Wrong password"), breaker: breaker)

      refute_received {:smtp_relay, {:mail_from, _line}}
    end
  end

  describe "credentials configured for a relay that offers no login" do
    # `auth: :always` alone refused such a relay outright, so an operator who
    # left the credentials filled in lost every email on upgrading.
    test "delivers without logging in and warns about the unused credentials", %{breaker: breaker} do
      relay = FakeSmtpRelay.start(auth: :not_offered)
      use_relay(relay)

      log =
        capture_log(fn ->
          assert {:ok, _receipt} = Delivery.deliver(email("No AUTH offered"), breaker: breaker)
        end)

      assert_receive {:smtp_relay, {:message, data}}
      assert data =~ "Subject: No AUTH offered"
      refute_received {:smtp_relay, {:auth, _mechanism}}
      assert log =~ "does not offer authentication"
    end
  end

  describe "a recipient the relay rejects" do
    @unknown_user "550 5.1.1 <guest@example.com>: Recipient address rejected: User unknown"

    test "is reported as a permanent rejection", %{breaker: breaker} do
      relay = FakeSmtpRelay.start(rcpt_reply: @unknown_user)
      use_relay(relay)

      assert {:error,
              {:recipient_rejected,
               %{
                 reason: {:send, {:permanent_failure, _host, message}},
                 recipients_masked: "g***@example.com"
               }}} = Delivery.deliver(email("Dead address"), breaker: breaker)

      assert message =~ "5.1.1"
    end

    # Three dead guest addresses in a minute used to pause all mail for five
    # minutes.
    test "does not count towards the circuit breaker", %{breaker: breaker} do
      relay = FakeSmtpRelay.start(rcpt_reply: @unknown_user)
      use_relay(relay)
      threshold = CircuitBreaker.status(breaker).config.failure_threshold

      for _attempt <- 1..(threshold * 2) do
        assert {:error, {:recipient_rejected, _reason}} =
                 Delivery.deliver(email("Dead address"), breaker: breaker)
      end

      assert CircuitBreaker.status(breaker).status == :closed
    end

    # A policy rejection says nothing about the address: every email would hit
    # it, so it must stay an ordinary, breaker-visible failure.
    test "stays a provider failure when the code is a relay policy", %{breaker: breaker} do
      relay = FakeSmtpRelay.start(rcpt_reply: "554 5.7.1 Relay access denied")
      use_relay(relay)

      assert {:error, {:send, {:permanent_failure, _host, _message}}} =
               Delivery.deliver(email("Relay denied"), breaker: breaker)

      assert CircuitBreaker.status(breaker).failure_count == 1
    end
  end

  describe "an address that would inject SMTP commands" do
    @injected "guest@example.com>\r\nRCPT TO:<victim@example.com"

    # No retry can deliver to it, and it says nothing about the relay.
    test "is a permanently rejected recipient, without opening a session or counting towards the breaker",
         %{breaker: breaker} do
      relay = FakeSmtpRelay.start()
      use_relay(relay)
      email = Email.to(email("Injected recipient"), {"Guest", @injected})

      assert {:error, {:recipient_rejected, %{reason: :invalid_recipient}}} =
               Delivery.deliver(email, breaker: breaker)

      refute_received {:smtp_relay, _event}
      assert CircuitBreaker.status(breaker).failure_count == 0
    end

    test "stays an ordinary failure when it is the sender's", %{breaker: breaker} do
      relay = FakeSmtpRelay.start()
      use_relay(relay)
      email = Email.from(email("Injected sender"), {"Host", @injected})

      assert {:error, {:invalid_address, @injected}} = Delivery.deliver(email, breaker: breaker)
      refute_received {:smtp_relay, _event}
      assert CircuitBreaker.status(breaker).failure_count == 1
    end
  end

  describe "an unreachable relay" do
    test "returns a retryable error instead of assuming delivery", %{breaker: breaker} do
      use_relay(%{port: closed_port()})

      assert {:error, {:retries_exceeded, {:network_failure, _host, {:error, :econnrefused}}}} =
               Delivery.deliver(email("Nobody listening"), breaker: breaker)
    end
  end

  describe "a relay that stops answering" do
    # gen_smtp waits 20 minutes per reply. Before the session was opened under
    # its own deadline, a relay that never greeted was indistinguishable from
    # one that stalled mid-delivery, so it was reported delivered and the
    # email silently dropped.
    test "before the session opens, returns a retryable error", %{breaker: breaker} do
      relay = FakeSmtpRelay.start(greet: false)
      use_relay(relay, session_timeout: 200)

      assert {:error, {:retries_exceeded, {:network_failure, _host, {:error, :timeout}}}} =
               Delivery.deliver(email("Relay never greets"), breaker: breaker)

      assert CircuitBreaker.status(breaker).failure_count == 1
    end

    # Once the message is on the wire it may well have been delivered, so a
    # retry could duplicate it.
    #
    # The send deadline has to outlast connecting, logging in and sending the
    # message, or it fires mid-handshake and the message never arrives. Warm,
    # that takes 90-320ms on a contended machine, and a CPU-throttled one can
    # stall for several hundred more, hence ten times that. The first delivery
    # in a fresh VM took 5.4s there, and in a partitioned suite this can be the
    # first. One delivery to a relay that answers takes the first-use cost
    # before the deadline starts counting.
    test "after taking the message, is assumed delivered and counted against the breaker", %{
      breaker: breaker
    } do
      use_relay(FakeSmtpRelay.start())
      assert {:ok, _receipt} = Delivery.deliver(email("Warm-up"), breaker: breaker)
      # A warm-up slow enough to hit the send deadline is assumed delivered,
      # which the breaker counts as a failure; say so here rather than as a
      # wrong count below.
      assert CircuitBreaker.status(breaker).failure_count == 0
      flush_relay_messages()

      relay = FakeSmtpRelay.start(after_data: :silent)
      use_relay(relay)
      setup_config(:tymeslot, :email_send_deadline_ms, 3_000)

      assert {:ok, :assumed_delivered} =
               Delivery.deliver(email("Relay stalls after DATA"), breaker: breaker)

      assert_received {:smtp_relay, {:message, data}}
      assert data =~ "Subject: Relay stalls after DATA"
      assert CircuitBreaker.status(breaker).failure_count == 1
    end
  end

  # `:session_timeout` is an adapter option, not an `SMTPConfig` one, so it is
  # layered onto the built configuration.
  defp use_relay(relay, overrides \\ []) do
    {adapter_overrides, build_overrides} = Keyword.split(overrides, [:session_timeout])

    config =
      [host: "localhost", port: relay.port, username: "user", password: "pass"]
      |> Keyword.merge(build_overrides)
      |> SMTPConfig.build()
      |> Keyword.merge(adapter_overrides)

    setup_config(:tymeslot, Tymeslot.Mailer, config)
  end

  defp flush_relay_messages do
    receive do
      {:smtp_relay, _event} -> flush_relay_messages()
    after
      0 -> :ok
    end
  end

  defp email(subject) do
    Email.new(
      to: [{"Guest", "guest@example.com"}],
      from: {"Tymeslot", "noreply@example.com"},
      subject: subject,
      text_body: "Plain-text body.",
      html_body: "<p>HTML body.</p>"
    )
  end

  defp closed_port do
    {:ok, listen} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, {_address, port}} = :inet.sockname(listen)
    :gen_tcp.close(listen)
    port
  end
end
