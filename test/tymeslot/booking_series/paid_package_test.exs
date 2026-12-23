defmodule Tymeslot.BookingSeries.PaidPackageTest do
  @moduledoc """
  A paid package end to end: one checkout at its one price holds a seat on
  every date, its payment books them all with one confirmation, and any end
  short of that (lapsed, failed, abandoned, swept, a date lost, moved or
  gone) books none, releases every date once and gives the money back.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :payments
  @moduletag :bookings
  @moduletag :integration

  import ExUnit.CaptureLog
  import Mox
  import Tymeslot.BookingSeriesTestHelpers, only: [email_jobs: 1]
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.PackageTestHelpers
  import Tymeslot.PaidPackageTestHelpers

  import Tymeslot.PaidSeriesTestHelpers,
    only: [account: 0, session_id: 0, stub_charge_backfill: 0]

  alias Ecto.Changeset
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.BookingSeries
  alias Tymeslot.BookingSeries.SeriesSchema
  alias Tymeslot.CalendarMock
  alias Tymeslot.Emails.EmailService
  alias Tymeslot.MeetingPayments.BookingPayments
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.Checkout
  alias Tymeslot.MeetingPayments.ConnectAccountRetirement
  alias Tymeslot.Meetings.PackageDates
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.Meetings.SeatHolds
  alias Tymeslot.Meetings.SeatHoldSchema
  alias Tymeslot.Meetings.Seats
  alias Tymeslot.Meetings.Workers.ExpireSeatHolds
  alias Tymeslot.MeetingTypes
  alias Tymeslot.PaidSeriesTestHelpers, as: Paid
  alias Tymeslot.Repo
  alias Tymeslot.StripeFixtures
  alias Tymeslot.StripeStub
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.SeriesAnnouncementWorker

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      meeting_payments_enabled: true
    )

    stub(CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end -> {:ok, []} end)

    stub(CalendarMock, :get_booking_integration_info, fn _context -> {:error, :no_integration} end)

    stub_charge_backfill()

    paid_package()
  end

  defp listen(lead), do: Phoenix.PubSub.subscribe(Tymeslot.PubSub, SeatHolds.topic(lead.id))

  defp occupied(ctx) do
    counts = ctx.dates |> Enum.map(& &1.id) |> Seats.seats_occupied_by_meeting()
    Enum.map(ctx.dates, &Map.get(counts, &1.id, 0))
  end

  # No seat, every hold released for `reason`, the series closed and the
  # booker told exactly once.
  defp assert_released(ctx, lead, reason) do
    assert Enum.map(package_holds(lead.series_id), &{&1.status, &1.released_reason}) ==
             List.duplicate({:released, reason}, 4)

    assert package_seats(lead.series_id) == []
    assert occupied(ctx) == [0, 0, 0, 0]
    assert closed?(lead.series_id)
    assert_received :expired
    refute_received :expired
  end

  defp assert_refunded_in_full(ctx) do
    assert [%{status: :paid} = payment] = host_payments(ctx)
    assert refunds_of(payment) == [{:late_payment, package_price_cents()}]
    refute_enqueued(worker: SeriesAnnouncementWorker)
  end

  # The dates whose calendar event is to be written again, for a seat taken.
  defp calendar_updates do
    for %{args: %{"action" => "update", "meeting_id" => id}} <-
          all_enqueued(worker: CalendarEventWorker),
        do: id
  end

  defp overdue(lead) do
    past = DateTime.add(DateTime.utc_now(:second), -10, :minute)

    for hold <- package_holds(lead.series_id),
        do: hold |> Changeset.change(expires_at: past) |> Repo.update!()
  end

  defp stripe_reports(session) do
    StripeStub.expect(:retrieve_checkout_session, 1, fn _request ->
      "checkout_session_payment"
      |> StripeFixtures.object(session)
      |> Map.put("id", session_id())
    end)
  end

  defp expect_checkout_expired do
    StripeStub.expect(:expire_checkout_session, 1, fn request ->
      assert request.path == "/v1/checkout/sessions/#{session_id()}/expire"
      assert request.headers["stripe-account"] == account()
      StripeFixtures.object("checkout_session_expired", %{"id" => session_id()})
    end)
  end

  # Other bookers, who take every place left on `date`.
  defp fill(date) do
    taken = Seats.seats_occupied(date.id)
    for _seat <- (taken + 1)..date.capacity//1, do: insert(:participant, meeting: date)
  end

  describe "booking" do
    test "holds every date behind one checkout at the package's price", ctx do
      Paid.expect_checkout()

      assert {:ok, :payment_required, result} = book_package(ctx.type, package_starts())
      assert %{meeting: first, seat_hold: lead, checkout_url: url} = result
      assert result |> Map.keys() |> Enum.sort() == [:checkout_url, :meeting, :seat_hold]
      assert url =~ session_id()
      assert first.id == hd(ctx.dates).id

      holds = package_holds(lead.series_id)
      assert lead.id == hd(holds).id

      assert Enum.map(holds, &{&1.meeting_id, &1.series_position, &1.status, &1.seats}) ==
               ctx.dates |> Enum.with_index(1) |> Enum.map(fn {d, i} -> {d.id, i, :held, 1} end)

      assert [_one_expiry] = holds |> Enum.map(& &1.expires_at) |> Enum.uniq()
      assert occupied(ctx) == [1, 1, 1, 1]
      assert PackageDates.booked?(ctx.type)

      assert_received {:checkout, form, _headers}
      refute_received {:checkout, _form, _headers}

      assert [%{"price_data" => price, "quantity" => "1"}] = form["line_items"]
      assert price["unit_amount"] == "10001"
      assert price["product_data"]["name"] == "Pottery course, 4 dates"
      assert form["client_reference_id"] == "seat_hold:" <> lead.id

      assert [payment] = host_payments(ctx)

      assert %{status: :pending, amount_cents: 10_001, seat_payment: true, series_id: nil} =
               payment

      assert payment.seat_hold_id == lead.id

      # Nothing is owed before it is paid.
      assert package_seats(lead.series_id) == []
      refute_enqueued(worker: SeriesAnnouncementWorker)
      assert calendar_updates() == []
      refute closed?(lead.series_id)
    end

    test "charges the price the series was booked at", ctx do
      Paid.expect_checkout()

      assert {:ok, :payment_required, %{seat_hold: lead}} =
               book_package(ctx.type, package_starts())

      series = Repo.get!(SeriesSchema, lead.series_id)
      assert series.unit_price_cents == package_price_cents()
      assert series.mode == :package
    end

    test "booked inside an embed returns from the checkout marked as such", ctx do
      Paid.expect_checkout()

      assert {:ok, :payment_required, %{seat_hold: lead}} =
               BookingSeries.book(
                 %{
                   duration: ctx.type.duration_minutes,
                   user_timezone: "Etc/UTC",
                   organizer_user_id: ctx.type.user_id,
                   meeting_type_id: ctx.type.id,
                   series: %{mode: :package, starts: package_starts()},
                   checkout_from_embed: true
                 },
                 %{"name" => "Ada Lovelace", "email" => "ada@example.com", "message" => ""}
               )

      assert_received {:checkout, form, _headers}
      assert form["success_url"] =~ "/payment-processing/seat/#{lead.id}?from_embed=1&session_id="
    end

    test "refuses a package with a full date and writes nothing", ctx do
      ctx.dates |> Enum.at(2) |> fill()

      assert {:error, {:occurrences_unavailable, [%{position: 3}]}} =
               book_package(ctx.type, package_starts())

      assert Repo.aggregate(SeriesSchema, :count) == 0
      assert host_payments(ctx) == []
      assert occupied(ctx) == [0, 0, 3, 0]
    end

    test "refuses a second checkout of the same booker", ctx do
      hold_package!(ctx.type)

      assert {:error, {:occurrences_unavailable, [%{status: {:unavailable, :seat_held}}]}} =
               book_package(ctx.type, package_starts())

      assert [_one_payment] = host_payments(ctx)

      assert occupied(ctx) == [1, 1, 1, 1]
    end

    test "a checkout that cannot open releases every date and closes the series", ctx do
      Paid.expect_checkout({:error_fixture, "api_error"})

      capture_log(fn ->
        assert {:error, :checkout_failed} = book_package(ctx.type, package_starts())
      end)

      assert [%{status: :failed, seat_hold_id: lead_id}] = host_payments(ctx)
      lead = SeatHolds.get(lead_id)

      assert Enum.map(package_holds(lead.series_id), & &1.released_reason) ==
               List.duplicate(:failed, 4)

      assert occupied(ctx) == [0, 0, 0, 0]
      assert closed?(lead.series_id)
    end
  end

  describe "a completed payment" do
    test "books every date with one confirmation", ctx do
      ref =
        TelemetryCapture.attach([
          [:tymeslot, :booking, :created],
          [:tymeslot, :booking_series, :created]
        ])

      lead = hold_package!(ctx.type)
      listen(lead)

      assert :ok = pay_package(lead)

      assert [first | _rest] = seats = package_seats(lead.series_id)

      assert Enum.map(seats, &{&1.meeting_id, &1.series_position, &1.email}) ==
               ctx.dates
               |> Enum.with_index(1)
               |> Enum.map(fn {d, i} -> {d.id, i, "ada@example.com"} end)

      assert Enum.map(package_holds(lead.series_id), &{&1.status, &1.participant_id}) ==
               Enum.map(seats, &{:converted, &1.id})

      assert occupied(ctx) == [1, 1, 1, 1]

      assert [%{status: :paid, participant_id: payer, meeting_id: paid_date} = payment] =
               host_payments(ctx)

      assert {payer, paid_date} == {first.id, hd(ctx.dates).id}
      assert refunds_of(payment) == []

      assert [%{args: %{"series_id" => announced}}] =
               all_enqueued(worker: SeriesAnnouncementWorker)

      assert announced == lead.series_id
      assert email_jobs("send_seat_confirmation_emails") == []

      assert Enum.sort(calendar_updates()) == ctx.dates |> Enum.map(& &1.id) |> Enum.sort()

      assert_received {:paid, paid_seat}
      assert paid_seat == first.id
      refute_received {:paid, _seat}

      for _date <- 1..4 do
        assert_received {[:tymeslot, :booking, :created], ^ref, _count,
                         %{kind: :series, gate: :payment}}
      end

      assert_received {[:tymeslot, :booking_series, :created], ^ref, _count, %{mode: :package}}
      refute_received {_event, ^ref, _measurements, _metadata}
    end

    test "is confirmed at the price of the whole package", ctx do
      with_scoped_config(:tymeslot, :email_service_module, EmailService)
      lead = hold_package!(ctx.type)
      assert :ok = pay_package(lead)

      assert :ok = perform_job(SeriesAnnouncementWorker, %{"series_id" => lead.series_id})
      Oban.drain_queue(queue: :emails)

      assert_received {:email, first}
      assert_received {:email, second}

      assert Enum.sort([first.subject, second.subject]) == [
               "Ada Lovelace booked a package of 4 dates",
               "Your package of 4 dates with Grace Hopper is booked"
             ]

      for email <- [first, second], body <- [email.text_body, email.html_body] do
        assert body =~ "Total paid: €100.01"
      end
    end

    test "is listed to the host as a package's, also once its holds are gone", ctx do
      lead = hold_package!(ctx.type)
      assert :ok = pay_package(lead)

      assert [payment] = BookingPayments.list_payments_for_host(ctx.host.user.id)
      assert BookingPaymentSchema.package?(payment)

      Repo.delete_all(SeatHoldSchema)

      assert [%{seat_hold: nil} = payment] =
               BookingPayments.list_payments_for_host(ctx.host.user.id)

      assert BookingPaymentSchema.package?(payment)
    end

    test "reported again changes nothing", ctx do
      lead = hold_package!(ctx.type)
      assert :ok = pay_package(lead)
      before = {package_seats(lead.series_id), package_holds(lead.series_id), host_payments(ctx)}

      assert :ok = pay_package(lead)
      assert :ok = pay_package(lead, "evt_PACKAGE_PAID_AGAIN")
      assert :ok = lapse_package(lead)

      assert {package_seats(lead.series_id), package_holds(lead.series_id), host_payments(ctx)} ==
               before

      assert [payment] = host_payments(ctx)
      assert refunds_of(payment) == []
      assert [_one] = all_enqueued(worker: SeriesAnnouncementWorker)
      refute closed?(lead.series_id)
    end

    test "after a date closed for sign-up still books the seats it reserved", ctx do
      lead = hold_package!(ctx.type)

      hd(ctx.dates)
      |> Changeset.change(registration_closes_at: DateTime.add(DateTime.utc_now(:second), -60))
      |> Repo.update!()

      assert :ok = pay_package(lead)
      assert length(package_seats(lead.series_id)) == 4
    end

    test "for a host awaiting deletion is refunded", ctx do
      lead = hold_package!(ctx.type)
      listen(lead)

      ctx.host.user
      |> Changeset.change(deletion_scheduled_at: DateTime.utc_now(:second))
      |> Repo.update!()

      assert :ok = pay_package(lead)
      assert_released(ctx, lead, :failed)
      assert_refunded_in_full(ctx)
    end

    test "whose series is gone books no single date and is refunded", ctx do
      lead = hold_package!(ctx.type)
      Repo.delete!(Repo.get!(SeriesSchema, lead.series_id))

      assert :ok = pay_package(lead)

      assert SeatHolds.get(lead.id).status == :released
      assert Seats.seats_occupied(lead.meeting_id) == 0
      assert_refunded_in_full(ctx)
    end
  end

  describe "a late payment" do
    test "books a package still as it was, its series open again", ctx do
      lead = hold_package!(ctx.type)
      assert :ok = lapse_package(lead)
      assert closed?(lead.series_id)

      assert :ok = pay_package(lead)

      assert length(package_seats(lead.series_id)) == 4
      refute closed?(lead.series_id)
      assert [_one] = all_enqueued(worker: SeriesAnnouncementWorker)
      assert [payment] = host_payments(ctx)
      assert refunds_of(payment) == []
    end

    for position <- [1, 3, 4] do
      test "with date #{position} filled meanwhile books none and is refunded once", ctx do
        lead = hold_package!(ctx.type)
        assert :ok = lapse_package(lead)
        ctx.dates |> Enum.at(unquote(position) - 1) |> fill()
        listen(lead)

        assert :ok = pay_package(lead)
        assert :ok = pay_package(lead, "evt_AGAIN")

        assert package_seats(lead.series_id) == []
        assert occupied(ctx) == List.replace_at([0, 0, 0, 0], unquote(position) - 1, 3)
        assert closed?(lead.series_id)
        assert_received :expired
        refute_received :expired
        assert_refunded_in_full(ctx)
      end
    end

    test "whose booker has since booked the package again is refunded", ctx do
      lead = hold_package!(ctx.type)
      assert :ok = lapse_package(lead)

      # A seat taken outside the holds, which only the write meets.
      insert(:participant, meeting: Enum.at(ctx.dates, 3), email: "ADA@example.com")

      assert :ok = pay_package(lead)

      assert package_seats(lead.series_id) == []
      assert occupied(ctx) == [0, 0, 0, 1]
      assert closed?(lead.series_id)
      assert_refunded_in_full(ctx)
    end

    test "for a package whose dates changed since is refunded", ctx do
      lead = hold_package!(ctx.type)
      assert :ok = lapse_package(lead)
      _fifth = plan!(ctx.type, at(33))

      assert :ok = pay_package(lead)

      assert package_seats(lead.series_id) == []
      assert occupied(ctx) == [0, 0, 0, 0]
      assert_refunded_in_full(ctx)
    end
  end

  describe "a checkout that ends unpaid" do
    test "releases every date once when it expires", ctx do
      lead = hold_package!(ctx.type)
      listen(lead)

      assert :ok = lapse_package(lead)
      assert :ok = lapse_package(lead, "evt_EXPIRED_AGAIN")

      assert_released(ctx, lead, :expired)
      assert [%{status: :failed}] = host_payments(ctx)
      assert BookingPayments.count_pending_payments_for_host(ctx.host.user.id) == 0
    end

    test "is ended by its lead when the booker abandons it", ctx do
      lead = hold_package!(ctx.type)
      expect_checkout_expired()

      assert :ok = Checkout.abandon_seat_checkout(lead.id)
    end

    test "releases every date when the host disconnects their account", ctx do
      lead = hold_package!(ctx.type)
      listen(lead)
      expect_checkout_expired()

      assert {:ok, %{cancelled_count: 1}} = ConnectAccountRetirement.disconnect(ctx.host.user)

      assert_released(ctx, lead, :failed)
    end
  end

  describe "the sweeper" do
    test "releases a package with no payment once, by its lead", ctx do
      lead = hold_package!(ctx.type)
      listen(lead)
      Repo.delete_all(BookingPaymentSchema)
      overdue(lead)

      assert {:ok, %{released: 1, errors: 0}} = perform_job(ExpireSeatHolds, %{})
      assert_released(ctx, lead, :failed)
    end

    test "leaves every date held while the checkout is open", ctx do
      lead = hold_package!(ctx.type)
      overdue(lead)
      stripe_reports(%{"status" => "open", "payment_status" => "unpaid"})

      assert {:ok, %{skipped: 1, released: 0}} = perform_job(ExpireSeatHolds, %{})
      assert occupied(ctx) == [1, 1, 1, 1]
      refute closed?(lead.series_id)
    end

    test "books every date of a package it finds paid", ctx do
      lead = hold_package!(ctx.type)
      overdue(lead)

      stripe_reports(%{
        "status" => "complete",
        "payment_status" => "paid",
        "amount_total" => package_price_cents(),
        "currency" => "eur",
        "payment_intent" => "pi_SERIES"
      })

      assert {:ok, %{reconciled: 1, released: 0}} = perform_job(ExpireSeatHolds, %{})
      assert length(package_seats(lead.series_id)) == 4
      assert [%{status: :paid}] = host_payments(ctx)
    end
  end

  describe "a date that moves or goes while the checkout is open" do
    for position <- [1, 3] do
      test "moving date #{position} releases them all, and a late payment is refunded", ctx do
        lead = hold_package!(ctx.type)
        listen(lead)
        expect_checkout_expired()

        date = Enum.at(ctx.dates, unquote(position) - 1)

        assert {:ok, _moved} =
                 PlannedSessions.move(
                   date,
                   ctx.host.user.id,
                   DateTime.add(date.start_time, 3600),
                   nil
                 )

        assert_released(ctx, lead, :session_moved)

        assert :ok = pay_package(lead)
        assert package_seats(lead.series_id) == []
        assert_refunded_in_full(ctx)
      end
    end

    test "deleting the type releases them all, and a late payment is refunded", ctx do
      lead = hold_package!(ctx.type)
      listen(lead)
      expect_checkout_expired()

      assert {:ok, _deleted} = MeetingTypes.delete_meeting_type(ctx.type)

      assert_released(ctx, lead, :meeting_cancelled)

      assert :ok = pay_package(lead)
      assert_refunded_in_full(ctx)
    end

    test "deleting a later date's calendar event does too", ctx do
      lead = hold_package!(ctx.type)
      listen(lead)
      expect_checkout_expired()

      assert {:ok, %{status: :cancelled}} = ctx.dates |> Enum.at(2) |> Cancel.execute_external()

      assert_released(ctx, lead, :meeting_cancelled)

      assert :ok = pay_package(lead)
      assert_refunded_in_full(ctx)
    end

    test "every booker's checkout of the package ends, another type's stays", ctx do
      ada = hold_package!(ctx.type)
      bob = insert_package_holds(ctx, "bob@example.com")
      other = insert(:seat_hold, email: "eve@example.com")
      expect_checkout_expired()

      [_first, second | _rest] = ctx.dates

      assert {:ok, _moved} =
               PlannedSessions.move(
                 second,
                 ctx.host.user.id,
                 DateTime.add(second.start_time, 3600),
                 nil
               )

      for lead <- [ada, bob] do
        assert Enum.map(package_holds(lead.series_id), & &1.released_reason) ==
                 List.duplicate(:session_moved, 4)

        assert closed?(lead.series_id)
      end

      assert SeatHolds.get(other.id).status == :held
    end
  end

  describe "the payment of a package" do
    test "is found by its series while held, booked and after its holds are pruned", ctx do
      lead = hold_package!(ctx.type)
      [%{id: id}] = host_payments(ctx)
      assert %{id: ^id} = BookingPayments.payment_for_series(lead.series_id)

      assert :ok = pay_package(lead)
      assert %{id: ^id, status: :paid} = BookingPayments.payment_for_series(lead.series_id)

      Repo.delete_all(SeatHoldSchema)
      assert %{id: ^id} = BookingPayments.payment_for_series(lead.series_id)

      series = Repo.get!(SeriesSchema, lead.series_id)
      assert BookingSeries.attendee_overview(series, ctx.host.profile).paid
    end
  end

  # A second booker's holds on every date, as an open checkout left them.
  defp insert_package_holds(ctx, email) do
    series =
      insert(:booking_series,
        mode: :package,
        frequency: nil,
        interval: nil,
        occurrences_count: 4,
        organizer_user: ctx.host.user,
        unit_price_cents: package_price_cents()
      )

    [lead | _rest] =
      for {date, position} <- Enum.with_index(ctx.dates, 1) do
        insert(:seat_hold,
          meeting: date,
          email: email,
          series_id: series.id,
          series_position: position
        )
      end

    lead
  end
end
