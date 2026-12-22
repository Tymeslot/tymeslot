defmodule TymeslotWeb.Dashboard.PaymentsSettingsOutstandingRefundsTest do
  @moduledoc """
  The payments screen's "Refunds outstanding" card.

  The recent-payments table cannot answer this question: it shows payment
  status without meeting status, so an unrefunded cancellation looks exactly
  like a booking that is still going ahead, and its 25-row window drops older
  ones off the screen. These tests pin that a cancelled booking still holding
  the attendee's money is visible and refundable from here, that it is scoped
  to its own host, and that a row past the 60-day window says so rather than
  offering a button that would fail.
  """

  use TymeslotWeb.ConnCase, async: true

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import Tymeslot.AuthTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Bookings.RescheduleRequestExpiry
  alias Tymeslot.Meetings.Approval
  alias Tymeslot.Repo
  alias Tymeslot.StripeStub
  alias Tymeslot.StripeStubResponses

  @moduletag :payments
  @moduletag :live

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      meeting_payments_enabled: true
    )
  end

  defp connected_host do
    user = insert(:user, onboarding_completed_at: DateTime.utc_now(:second))
    insert(:profile, user: user)

    insert(:connect_account,
      user: user,
      provider_account_id: "acct_#{System.unique_integer([:positive])}",
      charges_enabled: true,
      payouts_enabled: true,
      details_submitted: true
    )

    user
  end

  defp cancelled_payment_for(user, attrs \\ %{}) do
    meeting = insert(:meeting, status: :cancelled, cancelled_at: DateTime.utc_now(:second))

    defaults = %{
      host_user_id: user.id,
      host_email: user.email,
      provider_account_id: "acct_REFUND",
      meeting: meeting,
      attendee_email: "outofpocket@example.com",
      amount_cents: 5000,
      currency: "eur"
    }

    insert(:paid_booking_payment, Map.merge(defaults, Map.new(attrs)))
  end

  # The same payment legitimately appears in the recent-payments table too, so
  # every assertion about this card's controls is scoped to the card.
  defp refund_button(payment),
    do: "#outstanding-refunds button[phx-value-id='#{payment.id}']"

  defp open_payments(conn, user) do
    conn = log_in_user(conn, user)
    {:ok, view, html} = live(conn, "/dashboard/integrations?tab=payments")
    {view, html}
  end

  describe "the card" do
    test "shows a cancelled booking whose money the host still holds", %{conn: conn} do
      host = connected_host()
      cancelled_payment_for(host)

      {_view, html} = open_payments(conn, host)

      assert html =~ "Refunds outstanding"
      assert html =~ "outofpocket@example.com"
      assert html =~ "€50.00"
    end

    test "explains a cancelled row as a cancellation", %{conn: conn} do
      host = connected_host()
      cancelled_at = ~U[2026-03-14 10:00:00Z]

      payment =
        cancelled_payment_for(host, %{
          meeting: insert(:meeting, status: :cancelled, cancelled_at: cancelled_at)
        })

      {view, html} = open_payments(conn, host)

      assert html =~ "Cancelling never refunds on its own"
      refute html =~ "Expired bookings were paid for but never confirmed"
      assert has_element?(view, "#outstanding-refund-#{payment.id}", "Cancelled 14 Mar 2026")
    end

    # A payment that completed after its slot was taken leaves its booking
    # expired, with no cancellation date, and refunds it automatically.
    test "explains an expired row as an automatic refund, dated by its payment",
         %{conn: conn} do
      host = connected_host()

      payment =
        cancelled_payment_for(host, %{
          meeting: insert(:meeting, status: :expired),
          paid_at: ~U[2026-09-30 08:00:00Z]
        })

      {view, html} = open_payments(conn, host)

      assert html =~ "Expired bookings were paid for but never confirmed"
      assert html =~ "if one is still listed later, refund it here or in Stripe."
      refute html =~ "Cancelling never refunds on its own"
      assert has_element?(view, "#outstanding-refund-#{payment.id}", "Expired, paid 30 Sep 2026")
    end

    # The card shows a bounded window and says how much it leaves out; the
    # rows it shows are the oldest, an expired row placed by its payment
    # date among the cancellations, so the newest of 51 is the one left out.
    test "shows the oldest outstanding refunds when there are more than it lists",
         %{conn: conn} do
      host = connected_host()
      now = DateTime.utc_now(:second)

      cancelled =
        for hour <- 1..50 do
          meeting =
            insert(:meeting, status: :cancelled, cancelled_at: DateTime.add(now, -hour, :hour))

          cancelled_payment_for(host, %{meeting: meeting})
        end

      newest =
        cancelled_payment_for(host, %{meeting: insert(:meeting, status: :expired), paid_at: now})

      {view, html} = open_payments(conn, host)

      assert html =~ "Showing the 50 oldest of 51 outstanding refunds."
      refute has_element?(view, "#outstanding-refund-#{newest.id}")
      assert Enum.all?(cancelled, &has_element?(view, "#outstanding-refund-#{&1.id}"))
    end

    test "shows only the balance left after a partial refund", %{conn: conn} do
      host = connected_host()

      cancelled_payment_for(host, %{
        status: :partially_refunded,
        refunded_amount_cents: 2000
      })

      {_view, html} = open_payments(conn, host)

      assert html =~ "€30.00"
    end

    test "is absent entirely when nothing is outstanding", %{conn: conn} do
      host = connected_host()

      cancelled_payment_for(host, %{status: :refunded, refunded_amount_cents: 5000})

      {_view, html} = open_payments(conn, host)

      refute html =~ "Refunds outstanding"
    end

    test "is absent when the meeting is still going ahead", %{conn: conn} do
      host = connected_host()
      meeting = insert(:meeting, status: :confirmed)

      insert(:paid_booking_payment,
        host_user_id: host.id,
        host_email: host.email,
        meeting: meeting
      )

      {_view, html} = open_payments(conn, host)

      refute html =~ "Refunds outstanding"
    end

    test "never shows another host's outstanding cancellation", %{conn: conn} do
      viewer = connected_host()
      other = connected_host()
      cancelled_payment_for(other, %{attendee_email: "theirs@example.com"})

      {_view, html} = open_payments(conn, viewer)

      refute html =~ "theirs@example.com"
      refute html =~ "Refunds outstanding"
    end
  end

  # Declining a paid request records its refund, made at once by its job,
  # so the card only meets a declined booking whose automatic refund failed
  # (or is still being made), and must not tell the host that cancelling
  # never refunds.
  describe "a declined request" do
    defp declined_paid_request(host, meeting_attrs \\ %{}) do
      meeting =
        insert(
          :meeting,
          Map.merge(
            %{
              status: :awaiting_approval,
              organizer_user_id: host.id,
              approval_requested_at: DateTime.utc_now(:second),
              approval_deadline_at: DateTime.add(DateTime.utc_now(:second), 24, :hour)
            },
            meeting_attrs
          )
        )

      payment =
        cancelled_payment_for(host, %{
          meeting: meeting,
          provider_charge_id: "ch_DECLINED_#{System.unique_integer([:positive])}",
          paid_at: DateTime.utc_now(:second)
        })

      capture_log(fn ->
        assert {:ok, _declined} = Approval.decline(meeting, "Double-booked")
        Oban.drain_queue(queue: :payments, with_scheduled: true)
      end)

      payment
    end

    test "explains a row whose automatic refund failed as a decline", %{conn: conn} do
      host = connected_host()
      StripeStub.stub(:create_refund, {:error_fixture, "invalid_request_error"})

      payment = declined_paid_request(host)

      {view, html} = open_payments(conn, host)

      assert html =~
               "You declined these bookings, but their automatic refund didn&#39;t go through. Refund them here or in Stripe."

      refute html =~ "Cancelling never refunds on its own"
      assert has_element?(view, "#outstanding-refund-#{payment.id}", "Declined ")
      assert has_element?(view, refund_button(payment))
    end

    test "lists nothing once the automatic refund has gone through", %{conn: conn} do
      host = connected_host()
      StripeStub.stub(:create_refund, StripeStubResponses.refund("re_OK"))

      declined_paid_request(host)

      {_view, html} = open_payments(conn, host)

      refute html =~ "Refunds outstanding"
    end

    # A confirmed meeting sent back for approval by a reschedule is not
    # refunded when declined; the host chooses, as for a cancellation.
    test "explains a re-requested meeting, which declining never refunds, as a cancellation",
         %{conn: conn} do
      host = connected_host()

      payment = declined_paid_request(host, %{first_announced_at: DateTime.utc_now(:second)})

      {view, html} = open_payments(conn, host)

      assert html =~ "Cancelling never refunds on its own"
      refute html =~ "You declined these bookings"
      assert has_element?(view, "#outstanding-refund-#{payment.id}")
    end
  end

  # A confirmed booking whose move lapsed unanswered expires like a request
  # nobody approved, but nothing refunds it and its emails do not mention a
  # refund, so the card is the only thing telling the host the refund is
  # theirs to make. A first request that lapses is refunded automatically.
  describe "an expired booking" do
    @automatic "Their refund is issued automatically"
    @manual "They are not refunded automatically: refund them here or in Stripe."

    defp paid_request(host, meeting_attrs) do
      now = DateTime.utc_now(:second)

      meeting =
        insert(
          :meeting,
          Map.merge(
            %{
              status: :awaiting_approval,
              organizer_user_id: host.id,
              approval_requested_at: now,
              approval_deadline_at: DateTime.add(now, 24, :hour)
            },
            meeting_attrs
          )
        )

      payment =
        cancelled_payment_for(host, %{
          meeting: meeting,
          provider_charge_id: "ch_LAPSED_#{System.unique_integer([:positive])}",
          paid_at: now
        })

      {meeting, payment}
    end

    test "whose move the host never answered says the refund is the host's to make",
         %{conn: conn} do
      host = connected_host()
      {meeting, payment} = paid_request(host, %{first_announced_at: DateTime.utc_now(:second)})

      capture_log(fn ->
        assert {:ok, %{status: :expired}} = Approval.expire(meeting)
        Oban.drain_queue(queue: :payments, with_scheduled: true)
      end)

      {view, html} = open_payments(conn, host)

      assert html =~ @manual
      refute html =~ @automatic
      assert has_element?(view, refund_button(payment))
    end

    # Never announced, so `refunds_on_release?/1` answers true for it: only
    # the reschedule request itself says no refund is coming.
    test "whose reschedule request the attendee never answered says the refund is the host's to make",
         %{conn: conn} do
      host = connected_host()
      now = DateTime.utc_now(:second)

      {meeting, payment} =
        paid_request(host, %{
          status: :confirmed,
          approval_requested_at: nil,
          approval_deadline_at: nil,
          first_announced_at: nil,
          start_time: DateTime.add(now, -2, :day),
          end_time: DateTime.add(now, -2 * 86_400 + 3_600, :second),
          reschedule_requested_at: DateTime.add(now, -8, :day)
        })

      capture_log(fn ->
        assert {:ok, %{status: :expired}} = RescheduleRequestExpiry.expire(meeting)
      end)

      {view, html} = open_payments(conn, host)

      assert html =~ @manual
      refute html =~ @automatic
      assert has_element?(view, refund_button(payment))
    end

    test "whose first request lapsed unapproved says it refunds automatically",
         %{conn: conn} do
      host = connected_host()
      StripeStub.stub(:create_refund, {:error_fixture, "invalid_request_error"})
      {meeting, payment} = paid_request(host, %{})

      capture_log(fn ->
        assert {:ok, %{status: :expired}} = Approval.expire(meeting)
        Oban.drain_queue(queue: :payments, with_scheduled: true)
      end)

      {view, html} = open_payments(conn, host)

      assert html =~ @automatic
      refute html =~ @manual
      assert has_element?(view, "#outstanding-refund-#{payment.id}", "Expired, paid ")
    end
  end

  describe "refunding from the card" do
    test "the row offers a refund that opens the modal", %{conn: conn} do
      host = connected_host()
      payment = cancelled_payment_for(host)

      {view, _html} = open_payments(conn, host)

      assert has_element?(view, refund_button(payment)),
             "the outstanding row must offer a refund button"

      view |> element(refund_button(payment)) |> render_click()

      assert has_element?(view, "#refund-modal")
    end

    # A payment that completed after its slot was taken leaves its booking
    # expired, with no cancellation date, while the money is still owed.
    test "an expired booking paid after its slot was taken can be refunded", %{conn: conn} do
      host = connected_host()
      payment = cancelled_payment_for(host, %{meeting: insert(:meeting, status: :expired)})

      StripeStub.stub(:create_refund, fn request ->
        assert request.form["amount"] == "5000"
        StripeStubResponses.refund(request, "re_EXPIRED")
      end)

      {view, _html} = open_payments(conn, host)

      view |> element(refund_button(payment)) |> render_click()

      view
      |> form("#refund-form", %{"refund_type" => "full"})
      |> render_submit()

      render_async(view, 5_000)

      assert Repo.reload!(payment).status == :refunded
      refute has_element?(view, refund_button(payment))
    end

    # Part of the balance is still left to refund beside the pending part.
    test "a row with part of its balance being processed still offers the rest", %{
      conn: conn
    } do
      host = connected_host()
      payment = cancelled_payment_for(host)
      insert(:booking_payment_refund, booking_payment: payment, amount_cents: 2000)

      {view, _html} = open_payments(conn, host)

      assert has_element?(view, "#outstanding-refund-#{payment.id}", "€20.00 being processed")
      assert has_element?(view, refund_button(payment))
      refute has_element?(view, "#outstanding-refund-#{payment.id}", "Refund processing")
    end

    # Tymeslot is still making it: the host is not offered a second one.
    test "a row whose refund is still being processed says so in place of the button", %{
      conn: conn
    } do
      host = connected_host()
      payment = cancelled_payment_for(host)
      insert(:booking_payment_refund, booking_payment: payment, amount_cents: 5000)

      {view, _html} = open_payments(conn, host)

      assert has_element?(view, "#outstanding-refund-#{payment.id}", "Refund processing")
      assert has_element?(view, "#outstanding-refund-#{payment.id}", "€50.00")
      refute has_element?(view, refund_button(payment))
      refute has_element?(view, "#outstanding-refund-#{payment.id}", "Refund in Stripe")
    end

    # Past 60 days only the host's Stripe dashboard can settle it, so the row
    # stays listed (the debt is real) but offers no button that would fail.
    test "a row past the refund window points at Stripe instead", %{conn: conn} do
      host = connected_host()

      payment =
        cancelled_payment_for(host, %{
          paid_at: DateTime.add(DateTime.utc_now(:second), -61, :day)
        })

      {view, html} = open_payments(conn, host)

      assert html =~ "Refunds outstanding"
      assert html =~ "Refund in Stripe"
      refute has_element?(view, refund_button(payment))
    end
  end

  # Only the part not already pending is left for the host to settle, and
  # Tymeslot cannot refund it here, so the row points at Stripe for it while
  # still noting what is pending.
  describe "a row partly being processed that cannot be refunded here" do
    test "points at Stripe once the refund window has passed", %{conn: conn} do
      host = connected_host()

      payment =
        cancelled_payment_for(host, %{
          paid_at: DateTime.add(DateTime.utc_now(:second), -61, :day)
        })

      insert(:booking_payment_refund, booking_payment: payment, amount_cents: 2000)

      {view, _html} = open_payments(conn, host)

      assert has_element?(view, "#outstanding-refund-#{payment.id}", "Refund in Stripe")
      assert has_element?(view, "#outstanding-refund-#{payment.id}", "€20.00 being processed")
      refute has_element?(view, "#outstanding-refund-#{payment.id}", "Refund processing")
      refute has_element?(view, refund_button(payment))
    end

    test "points at Stripe once Stripe is disconnected", %{conn: conn} do
      host = connected_host()
      payment = cancelled_payment_for(host)
      insert(:booking_payment_refund, booking_payment: payment, amount_cents: 2000)

      {view, _html} = open_payments(conn, host)
      assert has_element?(view, refund_button(payment))

      view |> element("button[phx-click='open_disconnect_modal']") |> render_click()

      view
      |> element("#disconnect-modal [data-testid='confirm-disconnect-stripe']")
      |> render_click()

      assert has_element?(view, "#outstanding-refund-#{payment.id}", "Refund in Stripe")
      assert has_element?(view, "#outstanding-refund-#{payment.id}", "€20.00 being processed")
      refute has_element?(view, "#outstanding-refund-#{payment.id}", "Refund processing")
      refute has_element?(view, refund_button(payment))
    end
  end

  # The card used to live inside the "has a connect account" branch, so the one
  # record inside Tymeslot that the host was still holding an attendee's money
  # vanished at exactly the moment it mattered most. The soft delete detaches
  # the account row from the user, so there is nothing to resurrect: the card
  # has to work with no account at all.
  describe "disconnecting Stripe" do
    test "warns about the outstanding refunds before the host confirms", %{conn: conn} do
      host = connected_host()
      cancelled_payment_for(host)

      {view, _html} = open_payments(conn, host)

      html =
        view |> element("button[phx-click='open_disconnect_modal']") |> render_click()

      assert html =~ "You still owe 1 refund totalling €50.00"
      assert html =~ "refund it from your Stripe dashboard"
    end

    test "leaves the debt on screen, pointing at Stripe", %{conn: conn} do
      host = connected_host()
      payment = cancelled_payment_for(host)

      {view, _html} = open_payments(conn, host)
      assert has_element?(view, refund_button(payment))

      view |> element("button[phx-click='open_disconnect_modal']") |> render_click()

      html =
        view
        |> element("#disconnect-modal [data-testid='confirm-disconnect-stripe']")
        |> render_click()

      # The Connect call-to-action is back, and the debt is still above it.
      assert html =~ "Refunds outstanding"
      assert html =~ "outofpocket@example.com"
      assert html =~ "€50.00"
      assert html =~ "Refund in Stripe"
      assert html =~ "Your Stripe account is not connected"
      refute has_element?(view, refund_button(payment))
    end
  end
end
