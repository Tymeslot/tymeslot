defmodule Tymeslot.MeetingPayments.TelemetryTest do
  use Tymeslot.DataCase, async: true

  @moduletag :payments
  @moduletag :integration

  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionCompleted
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionExpired
  alias Tymeslot.MeetingPayments.Telemetry, as: PaymentsTelemetry
  alias Tymeslot.Test.TelemetryCapture

  describe "connect/2" do
    test "a refusal reason outside the set the connect code returns is reported as other" do
      ref = TelemetryCapture.attach([[:tymeslot, :meeting_payments, :connect]])

      assert :ok = PaymentsTelemetry.connect(:refused, {:unexpected, "detail"})
      assert :ok = PaymentsTelemetry.connect(:refused, :already_connected)

      assert_received {[:tymeslot, :meeting_payments, :connect], ^ref, %{count: 1},
                       %{stage: :refused, reason: :other}}

      assert_received {[:tymeslot, :meeting_payments, :connect], ^ref, %{count: 1},
                       %{stage: :refused, reason: :already_connected}}
    end
  end

  describe "emit_status_changed/3" do
    test "emits a telemetry event when from and to differ" do
      ref = TelemetryCapture.attach([PaymentsTelemetry.status_changed_event()])

      assert :ok = PaymentsTelemetry.emit_status_changed(:pending, :paid, :webhook_paid)

      assert_received {[_, _, :booking_payment, :status_changed], ^ref, %{count: 1},
                       %{from: :pending, to: :paid, reason: :webhook_paid}}
    end

    test "does not emit when status is unchanged" do
      ref = TelemetryCapture.attach([PaymentsTelemetry.status_changed_event()])

      assert :ok = PaymentsTelemetry.emit_status_changed(:paid, :paid, :webhook_paid)

      refute_received {_event, ^ref, _measurements, _metadata}
    end
  end

  describe "Webhook span" do
    test "emits :ok processed metadata on a fresh CheckoutSessionCompleted event" do
      meeting = insert(:meeting, status: :awaiting_payment)

      _bp =
        insert(:booking_payment,
          stripe_account_id: "acct_TEL_HOST",
          meeting: meeting,
          status: :pending,
          stripe_checkout_session_id: "cs_TEL_OK"
        )

      TelemetryCapture.attach([PaymentsTelemetry.webhook_event() ++ [:stop]])

      event = %{
        "id" => "evt_TEL_OK",
        "account" => "acct_TEL_HOST",
        "data" => %{
          "object" => %{
            "id" => "cs_TEL_OK",
            "client_reference_id" => meeting.id,
            "payment_intent" => "pi_TEL_OK",
            "payment_status" => "paid",
            "amount_total" => 5000,
            "currency" => "eur"
          }
        }
      }

      assert :ok = CheckoutSessionCompleted.handle(event)

      assert_received {[_, _, :webhook, :received, :stop], _ref, _measurements,
                       %{event_type: "checkout.session.completed", processed: :ok}}
    end

    test "a successful paid booking emits anonymous booking_payment_succeeded telemetry" do
      meeting = insert(:meeting, status: :awaiting_payment)

      _bp =
        insert(:booking_payment,
          stripe_account_id: "acct_TEL_HOST",
          meeting: meeting,
          status: :pending,
          currency: "eur",
          stripe_checkout_session_id: "cs_TEL_ANALYTICS"
        )

      ref =
        TelemetryCapture.attach([
          [:tymeslot, :meeting_payments, :booking_payment, :succeeded]
        ])

      event = %{
        "id" => "evt_TEL_ANALYTICS",
        "account" => "acct_TEL_HOST",
        "data" => %{
          "object" => %{
            "id" => "cs_TEL_ANALYTICS",
            "client_reference_id" => meeting.id,
            "payment_intent" => "pi_TEL_ANALYTICS",
            "payment_status" => "paid",
            "amount_total" => 5000,
            "currency" => "eur"
          }
        }
      }

      assert :ok = CheckoutSessionCompleted.handle(event)

      assert_received {[:tymeslot, :meeting_payments, :booking_payment, :succeeded], ^ref,
                       %{count: 1}, metadata}

      assert metadata == %{currency: "eur", has_video: false}
      refute Map.has_key?(metadata, :user_id)
      refute Map.has_key?(metadata, :amount)
    end

    test "a recovered paid booking also emits booking_payment_succeeded telemetry" do
      # Simulates the race where checkout.session.completed arrives after the
      # expiry webhook has already run — the meeting is expired and the payment
      # is failed. The slot is still free, so the booking is brought back.
      user = insert(:user)
      meeting = insert(:meeting, status: :expired, organizer_user_id: user.id)

      _bp =
        insert(:booking_payment,
          stripe_account_id: "acct_TEL_HOST",
          meeting: meeting,
          status: :failed,
          currency: "usd",
          stripe_checkout_session_id: "cs_TEL_RECOVERED"
        )

      ref =
        TelemetryCapture.attach([
          [:tymeslot, :meeting_payments, :booking_payment, :succeeded]
        ])

      event = %{
        "id" => "evt_TEL_RECOVERED",
        "account" => "acct_TEL_HOST",
        "data" => %{
          "object" => %{
            "id" => "cs_TEL_RECOVERED",
            "client_reference_id" => meeting.id,
            "payment_intent" => "pi_TEL_RECOVERED",
            "payment_status" => "paid",
            "amount_total" => 5000,
            "currency" => "usd"
          }
        }
      }

      assert :ok = CheckoutSessionCompleted.handle(event)

      assert_received {[:tymeslot, :meeting_payments, :booking_payment, :succeeded], ^ref,
                       %{count: 1}, metadata}

      assert metadata == %{currency: "usd", has_video: false}
      refute Map.has_key?(metadata, :user_id)
      refute Map.has_key?(metadata, :amount)
    end

    test "a payment in a currency outside the allowlist is reported as other" do
      meeting = insert(:meeting, status: :awaiting_payment)

      _bp =
        insert(:booking_payment,
          stripe_account_id: "acct_TEL_HOST",
          meeting: meeting,
          status: :pending,
          currency: "jpy",
          stripe_checkout_session_id: "cs_TEL_JPY"
        )

      ref =
        TelemetryCapture.attach([[:tymeslot, :meeting_payments, :booking_payment, :succeeded]])

      event = %{
        "id" => "evt_TEL_JPY",
        "account" => "acct_TEL_HOST",
        "data" => %{
          "object" => %{
            "id" => "cs_TEL_JPY",
            "client_reference_id" => meeting.id,
            "payment_intent" => "pi_TEL_JPY",
            "payment_status" => "paid",
            "amount_total" => 5000,
            "currency" => "jpy"
          }
        }
      }

      assert :ok = CheckoutSessionCompleted.handle(event)

      assert_received {[:tymeslot, :meeting_payments, :booking_payment, :succeeded], ^ref,
                       %{count: 1}, %{currency: "other", has_video: false}}
    end

    test "emits :idempotent_replay processed metadata on a replay" do
      meeting = insert(:meeting, status: :awaiting_payment)

      _bp =
        insert(:booking_payment,
          stripe_account_id: "acct_TEL_HOST",
          meeting: meeting,
          status: :paid,
          paid_at: DateTime.utc_now(:second),
          stripe_checkout_session_id: "cs_TEL_REPLAY",
          last_event_id: "evt_TEL_REPLAY"
        )

      TelemetryCapture.attach([PaymentsTelemetry.webhook_event() ++ [:stop]])

      event = %{
        "id" => "evt_TEL_REPLAY",
        "account" => "acct_TEL_HOST",
        "data" => %{
          "object" => %{
            "id" => "cs_TEL_REPLAY",
            "client_reference_id" => meeting.id
          }
        }
      }

      assert :ok = CheckoutSessionCompleted.handle(event)

      assert_received {[_, _, :webhook, :received, :stop], _ref, _measurements,
                       %{event_type: "checkout.session.completed", processed: :idempotent_replay}}
    end

    test "emits :error processed metadata on an invalid event" do
      TelemetryCapture.attach([PaymentsTelemetry.webhook_event() ++ [:stop]])

      assert {:error, :permanent, :invalid_event} =
               CheckoutSessionExpired.handle(%{"bogus" => true})

      assert_received {[_, _, :webhook, :received, :stop], _ref, _measurements,
                       %{event_type: "checkout.session.expired", processed: :error}}
    end
  end

  describe "status_changed wired into CheckoutSessionCompleted" do
    test "emits a status_changed event when the booking transitions pending → paid" do
      meeting = insert(:meeting, status: :awaiting_payment)

      _bp =
        insert(:booking_payment,
          stripe_account_id: "acct_TEL_HOST",
          meeting: meeting,
          status: :pending,
          stripe_checkout_session_id: "cs_STATUS"
        )

      TelemetryCapture.attach([PaymentsTelemetry.status_changed_event()])

      event = %{
        "id" => "evt_STATUS",
        "account" => "acct_TEL_HOST",
        "data" => %{
          "object" => %{
            "id" => "cs_STATUS",
            "client_reference_id" => meeting.id,
            "payment_intent" => "pi_STATUS",
            "payment_status" => "paid",
            "amount_total" => 5000,
            "currency" => "eur"
          }
        }
      }

      assert :ok = CheckoutSessionCompleted.handle(event)

      assert_received {[_, _, :booking_payment, :status_changed], _ref, %{count: 1},
                       %{from: :pending, to: :paid, reason: :webhook_paid}}
    end
  end
end
