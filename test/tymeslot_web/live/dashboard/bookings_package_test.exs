defmodule TymeslotWeb.Dashboard.BookingsPackageTest do
  @moduledoc """
  A booked package on the Meetings page: opened from a booker's entry on any
  of its dates, named a package with dates throughout, its remaining dates
  cancelled for that booker alone with the refund the dates to come are
  worth, and a single date of it refused.
  """

  use TymeslotWeb.LiveCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :meetings
  @moduletag :payments
  @moduletag :live

  import Mox
  import Phoenix.LiveViewTest
  import Tymeslot.AuthTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.PackageTestHelpers, only: [book_package: 3]
  import Tymeslot.PaidPackageTestHelpers
  import Tymeslot.PaidSeriesTestHelpers, only: [stub_charge_backfill: 0]

  alias Ecto.Changeset
  alias Tymeslot.BookingSeries.SeriesSchema
  alias Tymeslot.CalendarMock
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Repo

  @refusal "This date belongs to a package people have booked. Move it, or cancel each booking."

  setup :verify_on_exit!

  setup %{conn: conn} do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      meeting_payments_enabled: true
    )

    stub(CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end -> {:ok, []} end)

    stub(CalendarMock, :get_booking_integration_info, fn _context -> {:error, :no_integration} end)

    stub_charge_backfill()
    %{conn: conn}
  end

  defp paid_booking(_context) do
    ctx = paid_package()
    lead = hold_package!(ctx.type)
    :ok = pay_package(lead)
    [payment] = host_payments(ctx)
    Map.merge(ctx, %{series: Repo.get!(SeriesSchema, lead.series_id), payment: payment})
  end

  defp open_package(view, seat) do
    view |> element("#view-series-seat-#{seat.id}", "View package") |> render_click()
    view
  end

  # What the page says to the host, tags and ids aside.
  defp words(view, selector),
    do: view |> element(selector) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()

  describe "one booker's package" do
    setup :paid_booking

    test "opens from their seat, in the words of a package", %{conn: conn} = ctx do
      view = meetings_dashboard(conn, ctx.host.user)
      [first | _rest] = seats = package_seats(ctx.series.id)
      open_package(view, first)

      assert has_element?(view, "#series-modal", "Package booked by Ada Lovelace")
      assert has_element?(view, "[data-testid=series-payment]", "€100.01 paid")

      for seat <- seats do
        assert has_element?(
                 view,
                 "#series-session-#{seat.meeting_id}",
                 "Date #{seat.series_position} of 4"
               )
      end

      assert has_element?(
               view,
               "[data-testid=cancel-remaining-sessions]",
               "Cancel remaining dates"
             )

      refute words(view, "#series-modal") =~ ~r/series|session|rhythm/i
    end

    test "is cancelled whole, with all of its price refunded by default",
         %{conn: conn} = ctx do
      view = meetings_dashboard(conn, ctx.host.user)
      [first | _rest] = package_seats(ctx.series.id)

      # Someone else keeps their place on every date.
      bob = %{"name" => "Bob", "email" => "bob@example.com"}

      ctx.payment
      |> Changeset.change(
        provider_checkout_id: "cs_ADA_#{ctx.payment.id}",
        provider_payment_id: "pi_ADA_#{ctx.payment.id}",
        provider_charge_id: "ch_ADA_#{ctx.payment.id}"
      )
      |> Repo.update!()

      bobs = hold_package!(ctx.type, bob)
      :ok = pay_package(bobs, "evt_BOB_PAID")

      open_package(view, first)
      view |> element("[data-testid=cancel-remaining-sessions]") |> render_click()

      form = words(view, "#cancel-series-form")
      assert form =~ "Cancel Ada Lovelace's place on the 4 dates still to come?"
      assert form =~ "Refund the remaining dates (€100.01)."
      refute form =~ ~r/series|session/i

      view |> form("#cancel-series-form") |> render_submit()

      assert render(view) =~ "4 dates cancelled. Refund of €100.01 is being processed."
      assert refunds_of(ctx.payment) == [{:series_host, package_price_cents()}]
      assert Enum.reject(package_seats(ctx.series.id), & &1.cancelled_at) == []

      assert Enum.all?(package_seats(bobs.series_id), &ParticipantSchema.live?/1)
      assert Enum.all?(ctx.dates, &(Repo.reload!(&1).status == :confirmed))
    end

    test "once a date was held, refunds the share of those to come", %{conn: conn} = ctx do
      starts_at = DateTime.add(DateTime.utc_now(:second), -3, :day)

      ctx.dates
      |> hd()
      |> Changeset.change(start_time: starts_at, end_time: DateTime.add(starts_at, 1, :hour))
      |> Repo.update!()

      view = meetings_dashboard(conn, ctx.host.user)
      [_held, second | _rest] = package_seats(ctx.series.id)
      open_package(view, second)
      view |> element("[data-testid=cancel-remaining-sessions]") |> render_click()

      assert has_element?(view, "#cancel-series-form", "Refund the remaining dates (€75.00).")
      view |> form("#cancel-series-form") |> render_submit()

      assert render(view) =~ "3 dates cancelled. Refund of €75.00 is being processed."
      assert refunds_of(ctx.payment) == [{:series_host, 7_500}]
    end

    test "past the refund window, says no refund was made", %{conn: conn} = ctx do
      ctx.payment
      |> Changeset.change(paid_at: DateTime.add(DateTime.utc_now(:second), -61, :day))
      |> Repo.update!()

      view = meetings_dashboard(conn, ctx.host.user)
      [first | _rest] = package_seats(ctx.series.id)
      open_package(view, first)
      view |> element("[data-testid=cancel-remaining-sessions]") |> render_click()
      view |> form("#cancel-series-form") |> render_submit()

      assert render(view) =~ "4 dates cancelled without a refund: the payment is older"
      assert refunds_of(ctx.payment) == []
    end
  end

  describe "deleting the meeting type" do
    setup :paid_booking

    test "names each payment once, for the dates still to come", %{conn: conn} = ctx do
      starts_at = DateTime.add(DateTime.utc_now(:second), -3, :day)

      ctx.dates
      |> hd()
      |> Changeset.change(start_time: starts_at, end_time: DateTime.add(starts_at, 1, :hour))
      |> Repo.update!()

      # Logs the host in on `conn` with onboarding done.
      _meetings = meetings_dashboard(conn, ctx.host.user)

      {:ok, view, _html} =
        conn
        |> init_test_session(%{})
        |> fetch_session()
        |> log_in_user(ctx.host.user)
        |> live(~p"/dashboard/meeting-settings")

      view |> element("#meeting-type-card-delete-#{ctx.type.id}") |> render_click()

      assert has_element?(
               view,
               "[data-testid='delete-refunds-seats']",
               "€75.00 is refunded to 1 person, for the dates still to come."
             )

      refute has_element?(view, "[data-testid='delete-refunds-seats']", "in full")
    end
  end

  describe "a date of a booked package" do
    setup :paid_booking

    test "cannot be cancelled on its own, and the host is told what to do instead",
         %{conn: conn} = ctx do
      [first | _rest] = ctx.dates
      view = meetings_dashboard(conn, ctx.host.user)

      view
      |> with_target("#bookings-management")
      |> render_click("show_cancel_modal", %{"id" => first.id})

      assert render(view) =~ @refusal
      refute has_element?(view, "#cancel-meeting-modal form")
      assert Repo.get!(MeetingSchema, first.id).status == :confirmed
    end

    test "offers no Cancel", %{conn: conn} = ctx do
      view = meetings_dashboard(conn, ctx.host.user)

      for date <- ctx.dates do
        assert has_element?(view, "#cancel-meeting-#{date.id}[aria-disabled='true']")
        refute has_element?(view, "#cancel-meeting-#{date.id}[phx-click]")
      end

      assert render(view) =~ @refusal
    end

    test "is not said to be movable once it has started", %{conn: conn} = ctx do
      [first, second | _rest] = ctx.dates
      now = DateTime.utc_now(:second)

      first
      |> Changeset.change(
        start_time: DateTime.add(now, -10, :minute),
        end_time: DateTime.add(now, 30, :minute)
      )
      |> Repo.update!()

      view = meetings_dashboard(conn, ctx.host.user)

      assert has_element?(view, "#cancel-meeting-#{first.id}[disabled]")
      refute has_element?(view, "#cancel-meeting-#{first.id}[aria-disabled]")
      assert has_element?(view, "#cancel-meeting-#{second.id}[aria-disabled='true']")
    end

    test "says what was paid is for the package", %{conn: conn} = ctx do
      pills =
        conn
        |> meetings_dashboard(ctx.host.user)
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("[data-testid='participant-payment']")
        |> Enum.map(&String.trim(LazyHTML.text(&1)))

      assert pills == List.duplicate("€100.01 paid for the package", 4)
    end
  end

  test "Cancel is off only while someone is still paying", %{conn: conn} do
    ctx = paid_package()
    [first | _rest] = ctx.dates
    lead = hold_package!(ctx.type)

    view = meetings_dashboard(conn, ctx.host.user)
    assert has_element?(view, "#cancel-meeting-#{first.id}[aria-disabled='true']")
    assert render(view) =~ "Someone is booking the package this date belongs to right now."
    refute render(view) =~ @refusal

    :ok = lapse_package(lead)

    view = meetings_dashboard(conn, ctx.host.user)
    assert has_element?(view, "#cancel-meeting-#{first.id}[phx-click='show_cancel_modal']")
  end

  test "a cancel confirmed after someone booked the package is refused", %{conn: conn} do
    ctx = paid_package(payment_required: false, price_cents: nil)
    [first | _rest] = ctx.dates
    view = meetings_dashboard(conn, ctx.host.user)

    view
    |> with_target("#bookings-management")
    |> render_click("show_cancel_modal", %{"id" => first.id})

    {:ok, _booked} = book_package(ctx.type, package_starts(), %{})

    view
    |> with_target("#bookings-management")
    |> render_click("confirm_cancel_meeting", %{})

    assert render(view) =~ @refusal
    assert Repo.get!(MeetingSchema, first.id).status == :confirmed
  end
end
