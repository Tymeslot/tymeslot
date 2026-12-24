defmodule Tymeslot.Bookings.OrchestratorPaidBookingTest do
  @moduledoc """
  Integration coverage for the paid-booking branch of
  `Tymeslot.Bookings.Orchestrator.submit_booking/2`.

  When a meeting type has `payment_required: true` and the host has a
  charges-enabled Stripe Connect account, the orchestrator should:

    * persist the meeting with status `awaiting_payment`,
    * create a booking_payment snapshot,
    * call Stripe Checkout through the Stripe integration,
    * return `{:ok, :payment_required, %{meeting:, checkout_url:}}`.

  No emails or calendar jobs should be enqueued before payment.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :payments
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Bookings.Orchestrator
  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.ConnectAccountRetirement
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionCompleted
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionExpired
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.StripeFixtures
  alias Tymeslot.StripeStub
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.VideoRoomWorker

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      meeting_payments_enabled: true,
      payment_application_fee_bp: 50
    )

    TestMocks.setup_calendar_mocks()
    TestMocks.setup_email_mocks()

    Mox.stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end ->
      {:ok, []}
    end)

    user = insert(:user, email: "host-orchestrator-paid-booking@example.com", name: "Host")
    profile = insert(:profile, user: user, timezone: "Europe/Berlin")
    # Paid-booking flow is the subject here, so the host offers every hour of
    # every day and the schedule never refuses the bookings these tests make.
    _schedule = open_schedule_for(profile)

    insert(:connect_account,
      user: user,
      provider_account_id: "acct_HOST",
      default_currency: "eur",
      charges_enabled: true
    )

    meeting_type =
      insert(:meeting_type,
        user: user,
        name: "Paid Consult",
        duration_minutes: 30,
        is_active: true,
        payment_required: true,
        price_cents: 5000
      )

    %{user: user, meeting_type: meeting_type}
  end

  describe "submit_booking/2 — paid event type" do
    test "returns :payment_required tuple, persists awaiting_payment meeting, no email/video jobs",
         %{user: user, meeting_type: meeting_type} do
      StripeStub.expect(:create_checkout_session, 1, fn request ->
        assert request.headers["stripe-account"] == "acct_HOST"
        item = hd(request.form["line_items"])
        assert item["price_data"]["currency"] == "eur"
        assert item["price_data"]["unit_amount"] == "5000"
        assert request.form["payment_intent_data"]["application_fee_amount"] == "25"

        StripeFixtures.object("checkout_session_payment", %{
          "id" => "cs_TEST",
          "url" => "https://checkout.stripe.com/cs_TEST"
        })
      end)

      params = %{
        form_data: %{
          "name" => "Attendee",
          "email" => "attendee@example.com",
          "message" => ""
        },
        meeting_params: %{
          date: Date.add(Date.utc_today(), 1),
          time: "14:00",
          duration: "30min",
          user_timezone: "Europe/Berlin",
          organizer_user_id: user.id,
          meeting_type_id: meeting_type.id
        }
      }

      assert {:ok, :payment_required, %{meeting: meeting, checkout_url: url}} =
               Orchestrator.submit_booking(params)

      assert url =~ "checkout.stripe.com"
      assert meeting.status == :awaiting_payment
      assert meeting.attendee_email == "attendee@example.com"

      payment = BookingPaymentQueries.by_meeting_id(meeting.id)
      assert payment.status == :pending
      assert payment.amount_cents == 5000
      assert payment.application_fee_cents == 25
      assert payment.currency == "eur"
      assert payment.provider_checkout_id == "cs_TEST"

      refute_enqueued(worker: EmailWorker)
      refute_enqueued(worker: VideoRoomWorker)
    end

    # A paid type keeps its price when the host disconnects Stripe, so that it
    # resumes on reconnect. Refusing the booking up front is what stops one
    # being taken anyway: the meeting used to be persisted as
    # `awaiting_payment`, `CheckoutSessions` then refused for want of a
    # charges-enabled account, and the booker got the message on top of a
    # half-made booking that had to be expired.
    test "refuses a paid booking outright when the host cannot accept charges, creating no meeting",
         %{user: user, meeting_type: meeting_type} do
      ConnectAccountRetirement.disconnect(user)

      params = %{
        form_data: %{
          "name" => "Attendee",
          "email" => "attendee@example.com",
          "message" => ""
        },
        meeting_params: %{
          date: Date.add(Date.utc_today(), 1),
          time: "11:00",
          duration: "30min",
          user_timezone: "Europe/Berlin",
          organizer_user_id: user.id,
          meeting_type_id: meeting_type.id
        }
      }

      assert {:error, :payments_unavailable} = Orchestrator.submit_booking(params)

      assert Repo.aggregate(MeetingSchema, :count) == 0
    end

    # Stripe still reports charges_enabled after the host's plan stops granting
    # payments, so the pre-check must ask for the plan grant too; checkout
    # refusing later would leave a half-made booking behind.
    test "refuses a paid booking outright when the host's plan no longer grants payments, creating no meeting",
         %{user: user, meeting_type: meeting_type} do
      with_scoped_config(:tymeslot, meeting_payments_enabled: false)

      params = %{
        form_data: %{
          "name" => "Attendee",
          "email" => "attendee@example.com",
          "message" => ""
        },
        meeting_params: %{
          date: Date.add(Date.utc_today(), 1),
          time: "11:00",
          duration: "30min",
          user_timezone: "Europe/Berlin",
          organizer_user_id: user.id,
          meeting_type_id: meeting_type.id
        }
      }

      assert {:error, :payments_unavailable} = Orchestrator.submit_booking(params)

      assert Repo.aggregate(MeetingSchema, :count) == 0
    end

    test "expires the meeting, frees the slot, and returns a payment-oriented message when Stripe checkout creation fails",
         %{user: user, meeting_type: meeting_type} do
      # The Stripe call now runs outside the booking DB transaction, so the
      # meeting is no longer rolled back. Instead the orchestrator expires it on
      # checkout failure so the slot is released immediately.
      StripeStub.expect(:create_checkout_session, 1, {:error_fixture, "api_error"})

      params = %{
        form_data: %{
          "name" => "Attendee",
          "email" => "attendee@example.com",
          "message" => ""
        },
        meeting_params: %{
          date: Date.add(Date.utc_today(), 1),
          time: "16:00",
          duration: "30min",
          user_timezone: "Europe/Berlin",
          organizer_user_id: user.id,
          meeting_type_id: meeting_type.id
        }
      }

      # The domain layer surfaces the semantic :checkout_failed atom — never
      # the DB-save fallback — and the web layer renders it to a
      # payment-oriented message.
      assert {:error, :checkout_failed} = Orchestrator.submit_booking(params)

      # The just-created meeting is expired (slot released), not left dangling
      # in awaiting_payment — so no awaiting_payment meeting remains for the host.
      assert MeetingQueries.count_awaiting_payment_for_organizer(user.id) == 0
      assert [%{status: :failed}] = Repo.all(BookingPaymentSchema)
    end

    test "returns the semantic :checkout_failed atom when the connection to Stripe fails",
         %{user: user, meeting_type: meeting_type} do
      # The client returns a `Stripe.Error` struct, neither a known atom nor
      # a binary. `Create.classify_error/1` folds any `{:checkout_failed,
      # reason}` tuple (regardless of the inner reason's shape) to the single
      # `:checkout_failed` atom, so the error's internals never reach the
      # booker; the web layer renders a fixed payment-oriented message for
      # this atom. A lost connection is sent 3 times in all.
      StripeStub.expect(:create_checkout_session, 3, {:transport_error, :timeout})

      params = %{
        form_data: %{
          "name" => "Attendee",
          "email" => "attendee@example.com",
          "message" => ""
        },
        meeting_params: %{
          date: Date.add(Date.utc_today(), 1),
          time: "17:00",
          duration: "30min",
          user_timezone: "Europe/Berlin",
          organizer_user_id: user.id,
          meeting_type_id: meeting_type.id
        }
      }

      assert {:error, :checkout_failed} = Orchestrator.submit_booking(params)

      assert MeetingQueries.count_awaiting_payment_for_organizer(user.id) == 0
    end
  end

  describe "submit_booking/2 telemetry" do
    setup %{user: user, meeting_type: meeting_type} do
      ref =
        TelemetryCapture.attach([
          [:tymeslot, :booking, :submit, :stop],
          [:tymeslot, :booking, :created],
          [:tymeslot, :booking, :cancelled]
        ])

      params = %{
        form_data: %{
          "name" => "Attendee",
          "email" => "attendee@example.com",
          "message" => ""
        },
        meeting_params: %{
          date: Date.add(Date.utc_today(), 1),
          time: "14:00",
          duration: "30min",
          user_timezone: "Europe/Berlin",
          organizer_user_id: user.id,
          meeting_type_id: meeting_type.id
        }
      }

      %{ref: ref, params: params}
    end

    test "a booking sent to checkout is a payment_required submission, counted once paid", %{
      ref: ref,
      params: params
    } do
      payment = open_checkout(params)

      assert_received {[:tymeslot, :booking, :submit, :stop], ^ref, %{duration: duration},
                       metadata}

      assert is_integer(duration)

      assert Map.delete(metadata, :telemetry_span_context) ==
               %{submission: :new, outcome: :payment_required, reason: :none}

      refute_received {[:tymeslot, :booking, :created], ^ref, _measurements, _metadata}

      event = checkout_event("checkout.session.completed", payment, "paid")
      assert :ok = CheckoutSessionCompleted.handle(event)
      assert :ok = CheckoutSessionCompleted.handle(event)

      assert_received {[:tymeslot, :booking, :created], ^ref, %{count: 1},
                       %{kind: :one_to_one, gate: :payment}}

      refute_received {[:tymeslot, :booking, :created], ^ref, _measurements, _metadata}
    end

    test "a checkout that expires is counted neither as created nor as cancelled", %{
      ref: ref,
      params: params
    } do
      payment = open_checkout(params)
      event = checkout_event("checkout.session.expired", payment, "unpaid")

      assert :ok = CheckoutSessionExpired.handle(event)

      assert Repo.get!(MeetingSchema, payment.meeting_id).status == :expired
      refute_received {[:tymeslot, :booking, :created], ^ref, _measurements, _metadata}
      refute_received {[:tymeslot, :booking, :cancelled], ^ref, _measurements, _metadata}
    end

    test "a payment landing after its checkout expired is counted once, when it books", %{
      ref: ref,
      params: params
    } do
      payment = open_checkout(params)

      assert :ok =
               CheckoutSessionExpired.handle(
                 checkout_event("checkout.session.expired", payment, "unpaid")
               )

      assert :ok =
               CheckoutSessionCompleted.handle(
                 checkout_event("checkout.session.completed", payment, "paid")
               )

      assert Repo.get!(MeetingSchema, payment.meeting_id).status == :confirmed

      assert_received {[:tymeslot, :booking, :created], ^ref, %{count: 1},
                       %{kind: :one_to_one, gate: :payment}}

      refute_received {[:tymeslot, :booking, :created], ^ref, _measurements, _metadata}
    end

    test "a host who cannot accept charges is a failed submission, counted as nothing", %{
      ref: ref,
      user: user,
      params: params
    } do
      ConnectAccountRetirement.disconnect(user)

      assert {:error, :payments_unavailable} = Orchestrator.submit_booking(params)

      assert_received {[:tymeslot, :booking, :submit, :stop], ^ref, _measurements, metadata}

      assert Map.delete(metadata, :telemetry_span_context) ==
               %{submission: :new, outcome: :failed, reason: :payments_unavailable}

      refute_received {[:tymeslot, :booking, :created], ^ref, _measurements, _metadata}
    end

    test "a checkout that cannot be opened is a failed submission, counted as nothing", %{
      ref: ref,
      params: params
    } do
      StripeStub.expect(:create_checkout_session, 1, {:error_fixture, "api_error"})

      assert {:error, :checkout_failed} = Orchestrator.submit_booking(params)

      assert_received {[:tymeslot, :booking, :submit, :stop], ^ref, _measurements, metadata}

      assert Map.delete(metadata, :telemetry_span_context) ==
               %{submission: :new, outcome: :failed, reason: :checkout_failed}

      refute_received {[:tymeslot, :booking, :created], ^ref, _measurements, _metadata}
    end
  end

  # Submits the booking as far as its open checkout, and returns its payment.
  defp open_checkout(params) do
    StripeStub.expect(:create_checkout_session, 1, fn _request ->
      StripeFixtures.object("checkout_session_payment", %{
        "id" => "cs_TEST",
        "url" => "https://checkout.stripe.com/cs_TEST"
      })
    end)

    assert {:ok, :payment_required, %{meeting: meeting}} = Orchestrator.submit_booking(params)
    Repo.get_by!(BookingPaymentSchema, meeting_id: meeting.id)
  end

  defp checkout_event(type, payment, payment_status) do
    %{
      "id" => "evt_#{type}",
      "account" => "acct_HOST",
      "type" => type,
      "data" => %{
        "object" => %{
          "id" => payment.provider_checkout_id,
          "client_reference_id" => payment.meeting_id,
          "payment_intent" => "pi_TEST",
          "payment_status" => payment_status,
          "amount_total" => payment.amount_cents,
          "currency" => payment.currency
        }
      }
    }
  end
end
