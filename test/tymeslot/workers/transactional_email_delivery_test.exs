defmodule Tymeslot.Workers.TransactionalEmailDeliveryTest do
  @moduledoc """
  The Stripe-triggered email workers call `Emails.Delivery` directly rather
  than going through `EmailWorker`, so they inherit Oban's default backoff:
  five attempts exhausted in roughly ninety seconds. The mail breaker stays
  open for five minutes, so every attempt of a refund, dispute or
  account-restricted email used to be spent inside the outage and the email
  then dropped for good.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :emails
  @moduletag sync: :app_env

  import Tymeslot.AdminAlertsCaptureHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.WorkerTestHelpers, only: [persisted_job: 3]

  alias Swoosh.Email
  alias Tymeslot.Infrastructure.CircuitBreaker
  alias Tymeslot.Infrastructure.CircuitBreakerSupervisor
  alias Tymeslot.Test.FailingMailerAdapter
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.TransactionalEmailDelivery

  @suppressed_recipient {422,
                         %{
                           "ErrorCode" => 406,
                           "Message" => "You tried to send to recipient(s) marked as inactive."
                         }}

  setup do
    setup_config(:tymeslot, Tymeslot.Mailer, adapter: FailingMailerAdapter)
    CircuitBreaker.reset(CircuitBreakerSupervisor.email_breaker_name())
    on_exit(fn -> CircuitBreaker.reset(CircuitBreakerSupervisor.email_breaker_name()) end)
    :ok
  end

  defp valid_email do
    Email.new(
      to: [{"Recipient", "recipient@example.com"}],
      from: {"Tymeslot", "noreply@example.com"},
      subject: "Test subject",
      text_body: "Plain-text body.",
      html_body: "<p>HTML body.</p>"
    )
  end

  defp job(meta \\ %{}), do: %Oban.Job{attempt: 1, meta: meta}

  defp open_the_breaker do
    setup_config(:tymeslot, :test_delivery_error, :econnrefused)
    breaker = CircuitBreakerSupervisor.email_breaker_name()
    threshold = CircuitBreaker.status(breaker).config.failure_threshold

    for _attempt <- 1..threshold do
      TransactionalEmailDelivery.deliver(valid_email(), job(), "failed")
    end

    assert CircuitBreaker.status(breaker).status == :open
  end

  test "snoozes past the breaker's recovery window rather than retrying inside it" do
    open_the_breaker()

    assert {:snooze, seconds} = TransactionalEmailDelivery.deliver(valid_email(), job(), "failed")

    assert seconds >= CircuitBreakerSupervisor.email_breaker_recovery_seconds()
  end

  # The bug this guards against: a snoozing job never closes the gap between
  # `attempt` and `max_attempts`, whichever of the two Oban moves, so nothing
  # ever stopped a job whose provider never recovers from snoozing forever — no
  # dead-letter, no admin alert, invisible to every queue monitor. `SnoozePolicy`
  # bounds it against the job's own execution count instead.
  describe "handle_failure/4: bounded circuit-open snoozing" do
    test "keeps snoozing while under the bound" do
      assert {:snooze, _seconds} =
               TransactionalEmailDelivery.handle_failure(:circuit_open, "", job())

      assert {:snooze, _seconds} =
               TransactionalEmailDelivery.handle_failure(
                 :circuit_open,
                 "",
                 job(%{"snoozed" => 10})
               )
    end

    test "fails the job instead of snoozing once the bound is reached" do
      assert {:error, reason} =
               TransactionalEmailDelivery.handle_failure(
                 :circuit_open,
                 "",
                 job(%{"snoozed" => 11})
               )

      assert reason =~ "circuit breaker"
    end
  end

  # A delivering worker's job counts its own snoozes: the Stripe-triggered
  # workers used to pass none, so every run looked like the first and a
  # mailer that never recovered snoozed them for ever, with no alert.
  test "fails a job that has snoozed past the bound instead of snoozing again" do
    open_the_breaker()

    assert {:snooze, _seconds} =
             TransactionalEmailDelivery.deliver(valid_email(), job(%{"snoozed" => 10}), "failed")

    assert {:error, reason} =
             TransactionalEmailDelivery.deliver(valid_email(), job(%{"snoozed" => 11}), "failed")

    assert reason =~ "circuit breaker"
  end

  test "discards an address the provider has permanently rejected" do
    setup_config(:tymeslot, :test_delivery_error, @suppressed_recipient)

    assert {:discard, "Recipient permanently undeliverable"} =
             TransactionalEmailDelivery.deliver(valid_email(), job(), "failed")
  end

  # A discard emits Oban's `job:stop`, not `job:exception`, so error tracking
  # never records it. A rejected recipient — a host whose payouts
  # are restricted, or whose dispute email never arrives — must still surface
  # somewhere, so the rejection is reported directly instead.
  test "reports a permanently rejected recipient to AdminAlerts" do
    capture_admin_alerts()
    setup_config(:tymeslot, :test_delivery_error, @suppressed_recipient)

    assert {:discard, "Recipient permanently undeliverable"} =
             TransactionalEmailDelivery.deliver(valid_email(), job(), "failed",
               booking_payment_id: 42
             )

    assert_receive {:send_alert, :recipient_email_rejected, payload}
    assert payload.booking_payment_id == 42
    assert payload.summary =~ "Recipient permanently undeliverable"
  end

  # The provider's own message cannot be relied on to name the address, so
  # the alert carries it, masked, beside the provider's reason.
  test "names the masked recipient in the rejection alert" do
    capture_admin_alerts()
    setup_config(:tymeslot, :test_delivery_error, @suppressed_recipient)

    TransactionalEmailDelivery.deliver(valid_email(), job(), "failed", meeting_id: 7)

    assert_receive {:send_alert, :recipient_email_rejected, payload}
    assert payload.recipients_masked == "r***@example.com"
    assert payload.reason_message =~ "422"
    refute payload.reason_message =~ "recipients_masked"
  end

  test "retries an ordinary transport failure" do
    setup_config(:tymeslot, :test_delivery_error, :econnrefused)

    assert {:error, :econnrefused} =
             TransactionalEmailDelivery.deliver(valid_email(), job(), "failed")
  end

  # Oban stores the returned reason with the job.
  test "masks the recipient a mail server's refusal quotes, in the job's reason and the log" do
    LogCapture.attach(scope: :test)

    setup_config(
      :tymeslot,
      :test_delivery_error,
      {:temporary_failure, "mx.example.com", "451 4.3.0 <recipient@example.com>: try again"}
    )

    assert {:error, reason} =
             TransactionalEmailDelivery.deliver(valid_email(), job(), "Notice failed")

    assert "Notice failed: {:temporary_failure, " <> detail = reason
    assert detail =~ "451 4.3.0 <r***@example.com>: try again"

    assert %{meta: %{reason: logged}} = LogCapture.await_log("Notice failed")
    assert logged =~ "<r***@example.com>"
    refute logged =~ "recipient@example.com"
  end

  test "returns :ok when the provider accepts the message" do
    setup_config(:tymeslot, Tymeslot.Mailer, adapter: Swoosh.Adapters.Test)

    assert :ok = TransactionalEmailDelivery.deliver(valid_email(), job(), "failed")
  end

  test "an invalid explicit scheduling sender cannot fall back to the platform mailer" do
    setup_config(:tymeslot, Tymeslot.Mailer, adapter: Swoosh.Adapters.Test)

    assert {:error, :invalid_sender} =
             TransactionalEmailDelivery.deliver(valid_email(), job(), "failed", [],
               sender: :invalid
             )
  end

  # `handle_failure/4` is also what `EmailWorker` calls for these reasons, so
  # a rate limit means the same thing — a snooze, not a burned
  # attempt — everywhere in the email pipeline rather than only where the
  # job happens to carry an execution count.
  describe "handle_failure/4 for :rate_limited" do
    test "snoozes rather than retrying with an ordinary backoff" do
      assert {:snooze, seconds} =
               TransactionalEmailDelivery.handle_failure(:rate_limited, "", job())

      assert seconds > 0
    end

    test "scales the snooze with how often the job has run, and ends" do
      assert {:snooze, 60} = TransactionalEmailDelivery.handle_failure(:rate_limited, "", job())

      assert {:snooze, 300} =
               TransactionalEmailDelivery.handle_failure(
                 :rate_limited,
                 "",
                 job(%{"snoozed" => 4})
               )

      assert {:error, reason} =
               TransactionalEmailDelivery.handle_failure(
                 :rate_limited,
                 "",
                 job(%{"snoozed" => 9})
               )

      assert reason =~ "rate limited"
    end
  end

  describe "handle_failure/4 for :oauth_client_rejected" do
    test "waits longer than a day for the operator, then fails the job" do
      waits =
        0..99
        |> Stream.map(fn waited ->
          TransactionalEmailDelivery.handle_failure(
            :oauth_client_rejected,
            "",
            stored_job(%{"operator_waits" => waited, "snoozed" => waited})
          )
        end)
        |> Enum.take_while(&match?({:snooze, _seconds}, &1))

      assert Enum.sum_by(waits, &elem(&1, 1)) in (24 * 3600)..(48 * 3600)

      assert {:error, reason} =
               TransactionalEmailDelivery.handle_failure(
                 :oauth_client_rejected,
                 "",
                 stored_job(%{"operator_waits" => length(waits)})
               )

      assert reason =~ "OAuth app still refused"
    end

    test "uses up none of the patience meant for the provider, nor the other way round" do
      waited = job(%{"operator_waits" => 11, "snoozed" => 11})

      assert {:snooze, 60} =
               TransactionalEmailDelivery.handle_failure(:rate_limited, "", waited)

      assert {:snooze, _seconds} =
               TransactionalEmailDelivery.handle_failure(:circuit_open, "", waited)

      assert {:snooze, seconds} =
               TransactionalEmailDelivery.handle_failure(
                 :oauth_client_rejected,
                 "",
                 stored_job(%{"snoozed" => 11})
               )

      assert seconds in 300..360
    end
  end

  describe "handle_failure/4 for :no_free_slot" do
    test "comes back within seconds, then less often, never all at once" do
      assert {:snooze, first} = wait_for_slot(%{})
      assert first in 6..10

      assert {:snooze, later} = wait_for_slot(%{"slot_waits" => 100, "snoozed" => 100})
      assert later in 61..120

      spread = for _job <- 1..50, do: wait_for_slot(%{"slot_waits" => 100})
      assert spread |> Enum.uniq() |> length() > 10
    end

    test "waits longer than the largest group takes to go out, then fails the job" do
      waits =
        0..999
        |> Stream.map(&wait_for_slot(%{"slot_waits" => &1, "snoozed" => &1}))
        |> Enum.take_while(&match?({:snooze, _seconds}, &1))

      # A thousand sends through two slots, each taking its whole deadline.
      waited = Enum.sum_by(waits, &elem(&1, 1))
      assert waited > 1_000 * 20 / 2
      assert waited < 10 * 60 * 60

      spent = %{"slot_waits" => length(waits)}
      assert {:error, reason} = wait_for_slot(spent)
      assert reason =~ "No free sending slot"
    end

    test "uses up none of the patience meant for the provider, nor the other way round" do
      waited = %{"slot_waits" => 100, "snoozed" => 100}

      assert {:snooze, 60} =
               TransactionalEmailDelivery.handle_failure(:rate_limited, "", job(waited))

      assert {:snooze, _seconds} =
               TransactionalEmailDelivery.handle_failure(:circuit_open, "", job(waited))

      assert {:snooze, seconds} = wait_for_slot(%{"snoozed" => 9})
      assert seconds in 6..10
    end

    test "a wait that cannot be recorded costs an attempt, as it could not be bounded" do
      deleted = %{job() | id: 9_000_000_000}

      assert {:error, "No free sending slot"} =
               TransactionalEmailDelivery.handle_failure(:no_free_slot, "", deleted)
    end
  end

  # Oban's default backoff has these workers' five attempts spent in ninety
  # seconds, and one address alone never opens the breaker.
  describe "an answer that may mean a dead address or an outage" do
    setup do
      setup_config(:tymeslot, :test_delivery_error, {500, %{"message" => "failed to queue"}})
    end

    test "is tried again a few times over about an hour, then given up" do
      waits =
        0..99
        |> Stream.map(&deliver_in_doubt(%{"doubt_waits" => &1, "snoozed" => &1}))
        |> Enum.take_while(&match?({:snooze, _seconds}, &1))

      assert length(waits) in 4..8
      assert Enum.sum_by(waits, &elem(&1, 1)) in 3_000..4_500

      assert {:discard, reason} = deliver_in_doubt(%{"doubt_waits" => length(waits)})
      assert TransactionalEmailDelivery.given_up?(reason)
    end

    test "uses up none of the patience meant for the provider" do
      waited = job(%{"doubt_waits" => 5, "snoozed" => 5})

      assert {:snooze, 60} =
               TransactionalEmailDelivery.handle_failure(:rate_limited, "", waited)
    end

    test "costs an attempt when the wait cannot be recorded, as it could not be bounded" do
      deleted = %{job() | id: 9_000_000_000}

      assert {:error, "failed: {500, " <> _body} =
               TransactionalEmailDelivery.deliver(valid_email(), deleted, "failed")
    end
  end

  describe "handle_failure/4 for guests left over" do
    test "comes back a few times, well apart, then gives them up" do
      window = div(CircuitBreakerSupervisor.email_breaker_config().time_window, 1_000)

      waits =
        0..99
        |> Stream.map(&wait_for_guests(%{"guest_retries" => &1, "snoozed" => &1}))
        |> Enum.take_while(&match?({:snooze, _seconds}, &1))

      assert length(waits) in 2..4
      for {:snooze, seconds} <- waits, do: assert(seconds >= 2 * window)

      assert {:discard, _reason} = wait_for_guests(%{"guest_retries" => length(waits)})
    end

    test "uses up none of the patience meant for the provider" do
      waited = job(%{"guest_retries" => 3, "snoozed" => 3})

      assert {:snooze, 60} =
               TransactionalEmailDelivery.handle_failure(:rate_limited, "", waited)
    end

    test "a wait that cannot be recorded costs an attempt, as it could not be bounded" do
      deleted = %{job() | id: 9_000_000_000}

      assert {:error, "1 guest email(s) failed"} =
               TransactionalEmailDelivery.handle_failure({:guest_emails_failed, 1}, "", deleted)
    end
  end

  defp deliver_in_doubt(meta),
    do: TransactionalEmailDelivery.deliver(valid_email(), stored_job(meta), "failed")

  defp wait_for_guests(meta) do
    TransactionalEmailDelivery.handle_failure({:guest_emails_failed, 1}, "", stored_job(meta))
  end

  defp wait_for_slot(meta),
    do: TransactionalEmailDelivery.handle_failure(:no_free_slot, "", stored_job(meta))

  # Waits for a slot and for the operator are recorded on the job.
  defp stored_job(meta) do
    args = %{"action" => "send_no_password_to_reset", "user_id" => 1}
    persisted_job(EmailWorker, args, meta: meta)
  end
end
