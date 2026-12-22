defmodule Tymeslot.BookingSeries.PaidPackageRaceTest do
  @moduledoc """
  The payment of a package racing what else can settle its holds, on real
  connections staged by `Tymeslot.Test.RaceConductor` (see its moduledoc for
  why the module is synchronous and why `on_exit` deletes what it committed).

  However they interleave, the booker ends with a seat on every date or with
  none and all of their money back, and nothing deadlocks.
  """

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :payments
  @moduletag :bookings
  @moduletag :integration
  @moduletag sync: :sandbox

  import Ecto.Query, only: [from: 2]
  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.PackageTestHelpers
  import Tymeslot.PaidPackageTestHelpers
  import Tymeslot.Test.RaceConductor, only: [unboxed: 1]

  alias Ecto.Changeset
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.BookingSeries
  alias Tymeslot.BookingSeries.SeriesSchema
  alias Tymeslot.CalendarMock
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.ConnectAccountSchema
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionCompleted
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionExpired
  alias Tymeslot.MeetingPayments.RefundSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.Meetings.Workers.ExpireSeatHolds
  alias Tymeslot.MeetingTypes
  alias Tymeslot.PaidSeriesTestHelpers, as: Paid
  alias Tymeslot.Repo
  alias Tymeslot.StripeFixtures
  alias Tymeslot.StripeStub
  alias Tymeslot.Test.RaceConductor
  alias Tymeslot.Workers.SeriesAnnouncementWorker

  setup :set_mox_from_context

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      meeting_payments_enabled: true
    )

    stub(CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end -> {:ok, []} end)

    stub(CalendarMock, :get_booking_integration_info, fn _context -> {:error, :no_integration} end)

    Paid.stub_charge_backfill()
    RaceConductor.attach_parking()

    last_job_id = unboxed(fn -> Repo.aggregate(Oban.Job, :max, :id) || 0 end)
    ctx = unboxed(fn -> paid_package(max_participants: 2) end)
    host_id = ctx.host.user.id

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete_all(from(j in Oban.Job, where: j.id > ^last_job_id))
        payments = from(p in BookingPaymentSchema, where: p.host_user_id == ^host_id)

        Repo.delete_all(
          from(r in RefundSchema,
            where: r.booking_payment_id in subquery(from(p in payments, select: p.id))
          )
        )

        Repo.delete_all(payments)
        Repo.delete_all(from(m in MeetingSchema, where: m.organizer_user_id == ^host_id))
        Repo.delete_all(from(s in SeriesSchema, where: s.organizer_user_id == ^host_id))
        Repo.delete_all(from(a in ConnectAccountSchema, where: a.user_id == ^host_id))
        Repo.delete_all(from(u in UserSchema, where: u.id == ^host_id))
      end)
    end)

    ctx
  end

  # Runs `first` until the query `match` names, then `second` until it waits
  # on a lock `first` holds, then lets both finish. Returns both results.
  defp overlapping(first, match, second) do
    hold = RaceConductor.park_here(self())

    leader =
      Task.async(fn ->
        unboxed(fn ->
          RaceConductor.arm(hold, match)
          first.()
        end)
      end)

    assert_receive {:parked, pid}, 10_000
    follower = Task.async(fn -> unboxed(second) end)
    assert RaceConductor.await_finished_or_blocked(follower) == :blocked

    send(pid, :release)
    {Task.await(leader, 30_000), Task.await(follower, 30_000)}
  end

  defp seat_taken, do: RaceConductor.insert_into("meeting_participants")

  defp holds_released,
    do: &(&1[:source] == "seat_holds" and String.starts_with?(&1[:query], "UPDATE"))

  defp paying(event), do: fn -> CheckoutSessionCompleted.handle(event) end

  defp moving(ctx, date),
    do: fn ->
      PlannedSessions.move(date, ctx.host.user.id, DateTime.add(date.start_time, 3600), nil)
    end

  defp seats(lead), do: unboxed(fn -> length(package_seats(lead.series_id)) end)

  defp settled(ctx) do
    unboxed(fn ->
      assert [%{status: status} = payment] = host_payments(ctx)
      {status, refunds_of(payment)}
    end)
  end

  defp confirmations,
    do: unboxed(fn -> length(all_enqueued(worker: SeriesAnnouncementWorker)) end)

  defp assert_booked(ctx, lead) do
    assert seats(lead) == 4
    assert settled(ctx) == {:paid, []}
    assert confirmations() == 1
    refute unboxed(fn -> closed?(lead.series_id) end)
  end

  defp assert_refunded(ctx, lead) do
    assert seats(lead) == 0
    assert settled(ctx) == {:paid, [{:late_payment, package_price_cents()}]}
    assert confirmations() == 0
    assert unboxed(fn -> closed?(lead.series_id) end)
  end

  defp stripe_reports_paid do
    session =
      "checkout_session_payment"
      |> StripeFixtures.object(%{
        "status" => "complete",
        "payment_status" => "paid",
        "amount_total" => package_price_cents(),
        "currency" => "eur",
        "payment_intent" => "pi_SERIES"
      })
      |> Map.put("id", Paid.session_id())

    StripeStub.stub(:retrieve_checkout_session, session)
  end

  defp stub_checkout_expiry do
    expired = StripeFixtures.object("checkout_session_expired", %{"id" => Paid.session_id()})
    StripeStub.stub(:expire_checkout_session, expired)
  end

  describe "a payment being booked" do
    setup ctx do
      stub_checkout_expiry()
      lead = unboxed(fn -> hold_package!(ctx.type) end)
      %{lead: lead, event: paid_event(lead)}
    end

    test "is booked once beside a second report of it", %{lead: lead} = ctx do
      again = paid_event(lead, "evt_AGAIN")

      assert overlapping(paying(ctx.event), seat_taken(), paying(again)) == {:ok, :ok}
      assert_booked(ctx, lead)
    end

    test "is booked once beside the sweeper's own report of it", %{lead: lead} = ctx do
      stripe_reports_paid()

      unboxed(fn ->
        past = DateTime.add(DateTime.utc_now(:second), -10, :minute)

        for hold <- package_holds(lead.series_id),
            do: hold |> Changeset.change(expires_at: past) |> Repo.update!()
      end)

      sweep = fn -> perform_job(ExpireSeatHolds, %{}) end

      assert {:ok, {:ok, %{errors: 0, released: 0}}} =
               overlapping(paying(ctx.event), seat_taken(), sweep)

      assert_booked(ctx, lead)
    end

    test "stands against its checkout's expiry", %{lead: lead} = ctx do
      lapsed = lapsed_event(lead)
      expiring = fn -> CheckoutSessionExpired.handle(lapsed) end

      assert overlapping(paying(ctx.event), seat_taken(), expiring) == {:ok, :ok}
      assert_booked(ctx, lead)
    end

    test "takes its booker along when a date moves", %{lead: lead} = ctx do
      third = Enum.at(ctx.dates, 2)

      assert {:ok, {:ok, moved}} =
               overlapping(paying(ctx.event), seat_taken(), moving(ctx, third))

      assert moved.start_time == DateTime.add(third.start_time, 3600)
      assert_booked(ctx, lead)
    end

    test "is refunded once by the type's deletion", %{lead: lead} = ctx do
      deleting = fn -> MeetingTypes.delete_meeting_type(ctx.type) end

      assert {:ok, {:ok, _deleted}} = overlapping(paying(ctx.event), seat_taken(), deleting)

      assert seats(lead) == 4
      assert settled(ctx) == {:paid, [{:cancellation, package_price_cents()}]}
    end
  end

  describe "a payment reported while its holds are being released" do
    setup ctx do
      stub_checkout_expiry()
      lead = unboxed(fn -> hold_package!(ctx.type) end)
      %{lead: lead, event: paid_event(lead)}
    end

    test "by its checkout's expiry is booked, the dates being free", %{lead: lead} = ctx do
      lapsed = lapsed_event(lead)
      expiring = fn -> CheckoutSessionExpired.handle(lapsed) end

      assert overlapping(expiring, holds_released(), paying(ctx.event)) == {:ok, :ok}
      assert_booked(ctx, lead)
    end

    test "by a date's move is refunded once", %{lead: lead} = ctx do
      third = Enum.at(ctx.dates, 2)

      assert {{:ok, _moved}, :ok} =
               overlapping(moving(ctx, third), holds_released(), paying(ctx.event))

      assert_refunded(ctx, lead)
    end

    test "by a date's calendar event going is refunded once", %{lead: lead} = ctx do
      third = Enum.at(ctx.dates, 2)
      cancelled = &(&1[:source] == "meetings" and String.starts_with?(&1[:query], "UPDATE"))

      assert {{:ok, _cancelled}, :ok} =
               overlapping(
                 fn -> Cancel.execute_external(third) end,
                 cancelled,
                 paying(ctx.event)
               )

      assert_refunded(ctx, lead)
    end

    test "by the type's deletion is refunded once", %{lead: lead} = ctx do
      deleting = fn -> MeetingTypes.delete_meeting_type(ctx.type) end

      assert {{:ok, _deleted}, :ok} =
               overlapping(deleting, holds_released(), paying(ctx.event))

      assert_refunded(ctx, lead)
    end
  end

  describe "a booked package whose type is deleted" do
    setup ctx do
      lead = unboxed(fn -> hold_package!(ctx.type) end)
      event = paid_event(lead)
      :ok = unboxed(paying(event))
      %{lead: lead, series: unboxed(fn -> Repo.get!(SeriesSchema, lead.series_id) end)}
    end

    defp refund_recorded, do: RaceConductor.insert_into("booking_payment_refunds")

    test "twice at once is refunded once", ctx do
      deleting = fn -> MeetingTypes.delete_meeting_type(ctx.type) end

      overlapping(deleting, refund_recorded(), deleting)
      assert settled(ctx) == {:paid, [{:cancellation, package_price_cents()}]}
    end

    test "as the host cancels the booking is refunded once", ctx do
      cancelling = fn ->
        BookingSeries.cancel_remaining(ctx.series,
          caller: :organizer,
          acting_user: ctx.host.user
        )
      end

      deleting = fn -> MeetingTypes.delete_meeting_type(ctx.type) end

      assert {{:ok, _cancelled}, {:ok, _deleted}} =
               overlapping(cancelling, refund_recorded(), deleting)

      assert settled(ctx) == {:paid, [{:series_host, package_price_cents()}]}
    end

    test "before the host's cancellation gets to it is refunded once", ctx do
      cancelling = fn ->
        BookingSeries.cancel_remaining(ctx.series,
          caller: :organizer,
          acting_user: ctx.host.user
        )
      end

      deleting = fn -> MeetingTypes.delete_meeting_type(ctx.type) end

      assert {{:ok, _deleted}, _cancelled} =
               overlapping(deleting, refund_recorded(), cancelling)

      assert settled(ctx) == {:paid, [{:cancellation, package_price_cents()}]}
    end
  end

  test "of two bookers of the last seats one holds every date, the other none", ctx do
    unboxed(fn -> for date <- ctx.dates, do: insert(:participant, meeting: date) end)
    Paid.expect_checkout()

    booking = fn email ->
      fn hold ->
        RaceConductor.arm(hold, RaceConductor.insert_into("seat_holds"))
        book_package(ctx.type, package_starts(), %{"email" => email})
      end
    end

    results = RaceConductor.race([booking.("ada@example.com"), booking.("bob@example.com")])

    assert [%{seat_hold: lead}] = for({:ok, :payment_required, held} <- results, do: held)

    assert [{:occurrences_unavailable, [%{status: {:unavailable, _reason}} | _rest]}] =
             for({:error, reason} <- results, do: reason)

    unboxed(fn ->
      assert [_series] =
               Repo.all(from(s in SeriesSchema, where: s.organizer_user_id == ^ctx.host.user.id))

      assert length(package_holds(lead.series_id)) == 4
    end)
  end
end
