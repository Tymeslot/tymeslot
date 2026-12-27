defmodule Tymeslot.Bookings.CreateGroupPaidTest do
  @moduledoc false

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :payments
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Test.ChannelFanoutJobs, only: [run_channel_fanout: 0]

  alias Ecto.Changeset
  alias Tymeslot.Bookings.BookerGuests
  alias Tymeslot.Bookings.Create
  alias Tymeslot.MeetingPayments.Checkout
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionCompleted
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionExpired
  alias Tymeslot.MeetingPayments.SeatPaymentQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.Meetings.SeatHolds
  alias Tymeslot.Meetings.SeatHoldSchema
  alias Tymeslot.Meetings.Seats
  alias Tymeslot.Meetings.Workers.ExpireSeatHolds
  alias Tymeslot.SeatCheckoutTestHelpers
  alias Tymeslot.StripeFixtures
  alias Tymeslot.StripeStub
  alias Tymeslot.Test.EnqueuedJobs
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.SlackWorker
  alias Tymeslot.Workers.TelegramWorker
  alias Tymeslot.Workers.WebhookWorker

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      meeting_payments_enabled: true,
      payment_application_fee_bp: 0
    )

    TestMocks.stub_no_calendar_events()

    stub(Tymeslot.CalendarMock, :get_booking_integration_info, fn _context ->
      {:error, :no_integration}
    end)

    user = insert(:user)
    profile = insert(:profile, user: user)
    # The subject is the paid seat, so the schedule never refuses a booking.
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
        name: "Paid Class",
        max_participants: 4,
        allow_guests: true,
        payment_required: true,
        price_cents: 2000
      )

    meeting_params = %{
      date: Date.add(Date.utc_today(), 5),
      time: "10:00",
      duration: "30min",
      user_timezone: "Etc/UTC",
      organizer_user_id: user.id,
      meeting_type_id: meeting_type.id
    }

    %{user: user, meeting_type: meeting_type, meeting_params: meeting_params}
  end

  defp execute(ctx, email, extra_params \\ %{}) do
    Create.execute(
      Map.merge(ctx.meeting_params, extra_params),
      %{"name" => "Booker #{email}", "email" => email, "message" => "hello"}
    )
  end

  defp expect_checkout(:ok) do
    StripeStub.expect(:create_checkout_session, fn %{form: form} ->
      StripeFixtures.object("checkout_session_payment", %{
        "id" => "cs_" <> form["client_reference_id"],
        "url" => "https://checkout.stripe.com/x"
      })
    end)
  end

  # The meeting is only known once the seat transaction has run, so the test
  # subscribes to its payment topic as the checkout is opened for it.
  defp expect_checkout(:error) do
    StripeStub.expect(:create_checkout_session, fn %{form: form} ->
      :ok =
        Phoenix.PubSub.subscribe(
          Tymeslot.PubSub,
          Checkout.payment_topic(form["payment_intent_data"]["metadata"]["meeting_id"])
        )

      {:error_fixture, "api_error"}
    end)
  end

  defp expect_checkout, do: expect_checkout(:ok)

  # Books a seat as far as its open checkout, and returns its pending payment.
  defp open_checkout(ctx) do
    expect_checkout()

    assert {:ok, :payment_required, %{seat_hold: hold}} = execute(ctx, "one@example.com")
    SeatPaymentQueries.by_seat_hold_id(hold.id)
  end

  defp checkout_event(event_id, payment, object) do
    event_id
    |> SeatCheckoutTestHelpers.completed_event(payment, object)
    |> Map.put("account", "acct_HOST")
  end

  defp hold_for(email), do: Repo.get_by!(SeatHoldSchema, email: email)

  describe "booking telemetry" do
    setup do
      ref =
        TelemetryCapture.attach([
          [:tymeslot, :booking, :created],
          [:tymeslot, :booking, :cancelled]
        ])

      %{ref: ref}
    end

    test "a seat is counted as a booking once paid for, not when held", %{ref: ref} = ctx do
      payment = open_checkout(ctx)
      refute_received {_event, ^ref, _measurements, _metadata}

      event = checkout_event("evt_paid", payment, %{})
      assert :ok = CheckoutSessionCompleted.handle(event)
      assert :ok = CheckoutSessionCompleted.handle(event)

      assert_received {[:tymeslot, :booking, :created], ^ref, %{count: 1},
                       %{kind: :group_seat, gate: :payment}}

      refute_received {_event, ^ref, _measurements, _metadata}
    end

    test "a checkout that expires is counted neither as created nor as cancelled",
         %{ref: ref} = ctx do
      payment = open_checkout(ctx)

      event =
        "evt_expired"
        |> checkout_event(payment, %{"payment_status" => "unpaid", "status" => "expired"})
        |> Map.put("type", "checkout.session.expired")

      assert :ok = CheckoutSessionExpired.handle(event)

      assert SeatHolds.get(payment.seat_hold_id).status == :released
      refute_received {_event, ^ref, _measurements, _metadata}
    end

    test "a hold the sweeper releases is counted neither as created nor as cancelled",
         %{ref: ref} = ctx do
      payment = open_checkout(ctx)

      payment.seat_hold_id
      |> SeatHolds.get()
      |> Changeset.change(expires_at: DateTime.add(DateTime.utc_now(:second), -10, :minute))
      |> Repo.update!()

      StripeStub.expect(
        :retrieve_checkout_session,
        StripeFixtures.object("checkout_session_payment", %{
          "id" => payment.provider_checkout_id,
          "status" => "expired",
          "payment_status" => "unpaid"
        })
      )

      assert {:ok, %{reconciled: 1}} = perform_job(ExpireSeatHolds, %{})

      assert SeatHolds.get(payment.seat_hold_id).status == :released
      refute_received {_event, ^ref, _measurements, _metadata}
    end

    test "a checkout that cannot be opened is not counted", %{ref: ref} = ctx do
      expect_checkout(:error)
      assert {:error, :checkout_failed} = execute(ctx, "failed@example.com")
      refute_received {_event, ^ref, _measurements, _metadata}
    end
  end

  test "booking a paid group slot returns a checkout and holds the seats", ctx do
    expect_checkout()

    assert {:ok, :payment_required,
            %{meeting: meeting, seat_hold: %{seats: 2} = hold, checkout_url: url}} =
             execute(ctx, "one@example.com", %{guest_emails: ["guest@example.com"]})

    assert url == "https://checkout.stripe.com/x"
    assert meeting.status == :awaiting_payment
    assert hold.meeting_id == meeting.id
    assert ParticipantQueries.list_live_for_meeting(meeting.id) == []
    assert Seats.seats_left(meeting, 4) == 2

    payment = SeatPaymentQueries.by_seat_hold_id(hold.id)
    assert payment.amount_cents == 4000
    assert payment.seats == 2

    assert EnqueuedJobs.for_user(ctx.user) == []
  end

  # The booking form prices its submit with `BookerGuests.resolve/3`; the
  # hold must take, and the checkout charge, exactly those seats.
  test "a guest who is the booker takes no seat of their own, priced or held", ctx do
    expect_checkout()
    guests = ["One@Example.com ", "guest@example.com", "guest@example.com"]

    assert %{guest_emails: guests}
           |> BookerGuests.resolve("one@example.com", ctx.meeting_type)
           |> BookerGuests.people() == 2

    assert {:ok, :payment_required, %{seat_hold: %{seats: 2} = hold}} =
             execute(ctx, "one@example.com", %{guest_emails: guests})

    assert %{seats: 2, amount_cents: 4000} = SeatPaymentQueries.by_seat_hold_id(hold.id)
  end

  describe "a type that asks for a number of guests" do
    setup ctx do
      meeting_type =
        ctx.meeting_type
        |> Changeset.change(guest_mode: :number, max_participants: 10)
        |> Repo.update!()

      %{meeting_type: meeting_type}
    end

    test "charges a booking of four for four, and seats all four once paid", ctx do
      expect_checkout()

      assert {:ok, :payment_required, %{seat_hold: %{seats: 4} = hold}} =
               execute(ctx, "one@example.com", %{guest_count: 3})

      payment = SeatPaymentQueries.by_seat_hold_id(hold.id)
      assert %{seats: 4, amount_cents: 8000} = payment
      assert Seats.seats_left(Repo.get!(MeetingSchema, hold.meeting_id), 10) == 6

      assert :ok = CheckoutSessionCompleted.handle(checkout_event("evt_four", payment, %{}))

      assert [%{unnamed_guests: 3}] = ParticipantQueries.list_live_for_meeting(hold.meeting_id)
      assert Seats.seats_taken(hold.meeting_id) == 4
    end
  end

  test "a seat hold fires no automation", ctx do
    insert(:webhook, user: ctx.user, events: ["meeting.created"])
    insert(:slack_integration, user: ctx.user)
    insert(:telegram_integration, user: ctx.user)
    expect_checkout()

    assert {:ok, :payment_required, %{seat_hold: %{status: :held}}} =
             execute(ctx, "one@example.com")

    run_channel_fanout()
    refute_enqueued(worker: WebhookWorker)
    refute_enqueued(worker: SlackWorker)
    refute_enqueued(worker: TelegramWorker)
  end

  test "a failed checkout releases the hold and the slot", ctx do
    expect_checkout(:error)

    assert {:error, :checkout_failed} =
             execute(ctx, "one@example.com", %{guest_emails: ["guest@example.com"]})

    hold = hold_for("one@example.com")
    assert %{status: :released, released_reason: :failed} = hold
    assert SeatPaymentQueries.by_seat_hold_id(hold.id).status == :failed

    meeting = Repo.get!(MeetingSchema, hold.meeting_id)
    assert meeting.status == :expired
    assert Seats.seats_left(meeting, 4) == 4
    # A seat's outcome goes to its hold's topic, never the shared meeting's.
    refute_receive :expired
  end

  test "a failed checkout on a joined meeting leaves the meeting alone", ctx do
    expect_checkout()

    assert {:ok, :payment_required, %{meeting: meeting, seat_hold: first}} =
             execute(ctx, "one@example.com")

    # The first booker has paid: their hold became a participant and the
    # meeting was confirmed.
    meeting = meeting |> Changeset.change(status: :confirmed) |> Repo.update!()
    insert(:participant, meeting: meeting, email: "one@example.com")
    first |> Changeset.change(status: :converted) |> Repo.update!()

    expect_checkout(:error)
    assert {:error, :checkout_failed} = execute(ctx, "two@example.com")

    hold = hold_for("two@example.com")
    assert %{status: :released, released_reason: :failed} = hold
    assert SeatPaymentQueries.by_seat_hold_id(hold.id).status == :failed
    assert Repo.get!(MeetingSchema, meeting.id).status == :confirmed
    assert Seats.seats_left(meeting, 4) == 3
    refute_receive :expired
  end

  test "a failed checkout beside another booker's open hold keeps the meeting held", ctx do
    expect_checkout()
    assert {:ok, :payment_required, %{meeting: meeting}} = execute(ctx, "one@example.com")

    expect_checkout(:error)
    assert {:error, :checkout_failed} = execute(ctx, "two@example.com")

    assert SeatPaymentQueries.by_seat_hold_id(hold_for("two@example.com").id).status == :failed
    assert Repo.get!(MeetingSchema, meeting.id).status == :awaiting_payment
    assert SeatHolds.seats_held(meeting.id) == 1
    refute_receive :expired
  end

  # The first checkout is still open: the booker is told to finish it, not
  # that they have a seat.
  test "the same email cannot hold a seat twice", ctx do
    expect_checkout()
    assert {:ok, :payment_required, %{meeting: meeting}} = execute(ctx, "one@example.com")

    assert {:error, :seat_held} = execute(ctx, "ONE@example.com")
    assert SeatHolds.seats_held(meeting.id) == 1
  end

  test "a full slot is refused before any checkout", ctx do
    expect_checkout()

    assert {:ok, :payment_required, _result} =
             execute(ctx, "one@example.com", %{
               guest_emails: ["a@example.com", "b@example.com", "c@example.com"]
             })

    assert {:error, :slot_taken} = execute(ctx, "two@example.com")
  end

  test "a planned date given another length since the page showed it takes no payment", ctx do
    type = ctx.meeting_type |> Changeset.change(fixed_dates: true) |> Repo.update!()

    {:ok, date} =
      PlannedSessions.add(
        type,
        ctx.user.id,
        DateTime.new!(ctx.meeting_params.date, ~T[10:00:00], "Etc/UTC"),
        duration_minutes: 60
      )

    shown_end = DateTime.add(date.start_time, 30, :minute)

    assert {:error, :session_length_changed} =
             execute(ctx, "one@example.com", %{shown_end: shown_end})

    assert Repo.all(SeatHoldSchema) == []

    expect_checkout()

    assert {:ok, :payment_required, %{seat_hold: _hold}} =
             execute(ctx, "one@example.com", %{shown_end: date.end_time})
  end

  test "a free group type books a participant as before", ctx do
    ctx.meeting_type
    |> Changeset.change(payment_required: false, price_cents: nil)
    |> Repo.update!()

    assert {:ok, %MeetingSchema{} = meeting} = execute(ctx, "one@example.com")
    assert meeting.status == :confirmed
    assert [%{email: "one@example.com"}] = ParticipantQueries.list_live_for_meeting(meeting.id)
    assert SeatHolds.seats_held(meeting.id) == 0
    assert_enqueued(worker: CalendarEventWorker, args: %{"meeting_id" => meeting.id})
  end
end
