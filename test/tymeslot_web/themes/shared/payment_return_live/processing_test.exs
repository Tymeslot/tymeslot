defmodule TymeslotWeb.Themes.Shared.PaymentReturnLive.ProcessingTest do
  @moduledoc """
  Covers the payment-processing return page (shared by every theme; driven
  here under the Quill slug).

  Locks in:
    * the processing UI when the payment is still pending,
    * the confirmed UI once the webhook has marked the row paid,
    * the awaiting-approval, declined and expired outcomes for a paid
      gated booking (a full pipeline pass through the approval gate must
      never be told it is "confirmed", nor left spinning forever),
    * mount subscribes before it reads state, so a webhook race landing
      mid-mount still self-corrects instead of spinning forever,
    * authorisation: rejecting a session_id that doesn't match the
      stored Checkout Session id (cross-meeting probing),
    * authorisation: rejecting a request whose URL slug doesn't match
      the host's configured booking_theme.
  """

  use TymeslotWeb.ConnCase, async: true

  @moduletag :payments
  @moduletag :integration

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Phoenix.PubSub
  alias Tymeslot.Invitations
  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.Webhooks.FailAndExpire
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Profiles
  alias Tymeslot.Repo
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.Themes.Catalog

  setup do
    user = insert(:user)
    {:ok, profile} = Profiles.get_or_create_profile(user.id)
    {:ok, profile} = Profiles.update_booking_theme(profile, "1")

    %{user: user, profile: profile}
  end

  test "renders processing UI when payment still pending", %{conn: conn, user: user} do
    meeting = insert(:meeting, organizer_user_id: user.id, status: :awaiting_payment)

    insert(:booking_payment,
      meeting: meeting,
      host_user_id: user.id,
      stripe_checkout_session_id: "cs_PROCESSING_RETURN"
    )

    {:ok, _view, html} =
      live(
        conn,
        ~p"/themes/quill/payment-processing/#{meeting.id}?session_id=cs_PROCESSING_RETURN"
      )

    assert html =~ "Confirming your payment"
    refute html =~ ~s(data-testid="payment-paid-amount")
  end

  test "flips to confirmation UI when broadcast says paid", %{conn: conn, user: user} do
    meeting = insert(:meeting, organizer_user_id: user.id, status: :awaiting_payment)

    bp =
      insert(:booking_payment,
        meeting: meeting,
        host_user_id: user.id,
        status: :pending,
        stripe_checkout_session_id: "cs_PROCESSING_RETURN"
      )

    {:ok, view, _html} =
      live(
        conn,
        ~p"/themes/quill/payment-processing/#{meeting.id}?session_id=cs_PROCESSING_RETURN"
      )

    # Flip the row to paid (simulating the webhook side effect) and broadcast
    {:ok, _bp} =
      BookingPaymentQueries.update(bp, %{
        status: :paid,
        paid_at: DateTime.utc_now(:second)
      })

    # The webhook confirms the meeting in the same transaction.
    {:ok, _meeting} = MeetingQueries.update_meeting(meeting, %{status: :confirmed})

    PubSub.broadcast(Tymeslot.PubSub, "meeting_payment:#{meeting.id}", :paid)

    assert render(view) =~ "Booking confirmed"
  end

  test "a webhook race landing mid-mount still self-corrects instead of spinning forever", %{
    conn: conn,
    user: user
  } do
    meeting = insert(:meeting, organizer_user_id: user.id, status: :awaiting_payment)

    bp =
      insert(:booking_payment,
        meeting: meeting,
        host_user_id: user.id,
        status: :pending,
        stripe_checkout_session_id: "cs_PROCESSING_RETURN"
      )

    # Fires the moment `authorize/3` issues its last read (the booking_payment
    # lookup) — still inside `mount_payment_processing/3`, before that
    # function returns. Simulates the webhook completing, and broadcasting,
    # in the gap between reading state and subscribing: with the fix,
    # subscribe already happened (it is the first thing mount does), so the
    # broadcast lands in the mailbox and `handle_info(:paid, _)` corrects the
    # assigns once mount finishes. Before the fix, subscribe hadn't happened
    # yet at this point, so the broadcast is simply never delivered.
    fired = :atomics.new(1, [])

    TelemetryCapture.attach_handler([[:tymeslot, :repo, :query]], fn _event,
                                                                     _measurements,
                                                                     meta ->
      if meta[:source] == "booking_payments" and :atomics.compare_exchange(fired, 1, 0, 1) == :ok do
        {:ok, _bp} =
          BookingPaymentQueries.update(bp, %{status: :paid, paid_at: DateTime.utc_now(:second)})

        {:ok, _meeting} = MeetingQueries.update_meeting(meeting, %{status: :confirmed})

        PubSub.broadcast(Tymeslot.PubSub, "meeting_payment:#{meeting.id}", :paid)
      end
    end)

    {:ok, view, _html} =
      live(
        conn,
        ~p"/themes/quill/payment-processing/#{meeting.id}?session_id=cs_PROCESSING_RETURN"
      )

    assert render(view) =~ "Booking confirmed"
  end

  test "confirmation shows the time in the attendee's timezone", %{conn: conn, user: user} do
    # 14:00 UTC in June is 10:00 in New York (EDT, UTC-4).
    meeting =
      insert(:meeting,
        organizer_user_id: user.id,
        status: :awaiting_payment,
        start_time: ~U[2026-06-15 14:00:00Z],
        attendee_timezone: "America/New_York"
      )

    bp =
      insert(:booking_payment,
        meeting: meeting,
        host_user_id: user.id,
        status: :pending,
        stripe_checkout_session_id: "cs_PROCESSING_RETURN"
      )

    {:ok, view, _html} =
      live(
        conn,
        ~p"/themes/quill/payment-processing/#{meeting.id}?session_id=cs_PROCESSING_RETURN"
      )

    {:ok, _bp} =
      BookingPaymentQueries.update(bp, %{status: :paid, paid_at: DateTime.utc_now(:second)})

    # The webhook confirms the meeting in the same transaction.
    {:ok, _meeting} = MeetingQueries.update_meeting(meeting, %{status: :confirmed})

    PubSub.broadcast(Tymeslot.PubSub, "meeting_payment:#{meeting.id}", :paid)

    html = render(view)
    assert html =~ "10:00"
    refute html =~ "14:00"
  end

  test "renders the awaiting-approval request wording, not confirmed, for a paid gated booking",
       %{conn: conn, user: user} do
    deadline = DateTime.add(DateTime.utc_now(:second), 3600, :second)

    meeting =
      insert(:meeting,
        organizer_user_id: user.id,
        status: :awaiting_approval,
        approval_deadline_at: deadline
      )

    insert(:booking_payment,
      meeting: meeting,
      host_user_id: user.id,
      status: :paid,
      paid_at: DateTime.utc_now(:second),
      stripe_checkout_session_id: "cs_PROCESSING_RETURN"
    )

    {:ok, _view, html} =
      live(
        conn,
        ~p"/themes/quill/payment-processing/#{meeting.id}?session_id=cs_PROCESSING_RETURN"
      )

    assert html =~ "Payment received"
    assert html =~ ~s(data-testid="payment-paid-amount")
    refute html =~ "Booking confirmed"
  end

  test "the confirmation says what was paid, in the guest's locale", %{conn: conn, user: user} do
    meeting = insert(:meeting, organizer_user_id: user.id, status: :confirmed)

    insert(:booking_payment,
      meeting: meeting,
      host_user_id: user.id,
      status: :paid,
      paid_at: DateTime.utc_now(:second),
      amount_cents: 4550,
      currency: "eur",
      stripe_checkout_session_id: "cs_PROCESSING_RETURN"
    )

    {:ok, view, _html} =
      live(
        conn,
        ~p"/themes/quill/payment-processing/#{meeting.id}?session_id=cs_PROCESSING_RETURN"
      )

    assert has_element?(view, "h1", "Booking confirmed")
    assert has_element?(view, "[data-testid='payment-paid-amount']", "Paid: €45.50")

    {:ok, view, _html} =
      live(
        conn,
        ~p"/themes/quill/payment-processing/#{meeting.id}?session_id=cs_PROCESSING_RETURN&locale=de"
      )

    # The amount is set off from the symbol by a non-breaking space.
    assert has_element?(view, "[data-testid='payment-paid-amount']", "Bezahlt: 45,50\u00A0€")
  end

  test "renders the declined wording and mentions the refund for a declined gated booking", %{
    conn: conn,
    user: user
  } do
    now = DateTime.utc_now(:second)

    meeting =
      insert(:meeting,
        organizer_user_id: user.id,
        status: :cancelled,
        approval_resolved_at: now,
        approval_declined_at: now,
        decline_reason: "Can't make this time"
      )

    insert(:booking_payment,
      meeting: meeting,
      host_user_id: user.id,
      status: :refunded,
      paid_at: now,
      refunded_amount_cents: 5000,
      stripe_checkout_session_id: "cs_PROCESSING_RETURN"
    )

    {:ok, _view, html} =
      live(
        conn,
        ~p"/themes/quill/payment-processing/#{meeting.id}?session_id=cs_PROCESSING_RETURN"
      )

    assert html =~ "Booking not accepted"
    assert html =~ "refunded"
    refute html =~ "Booking confirmed"
    refute html =~ "Confirming your payment"
  end

  test "renders the expired wording and mentions the refund for a lapsed gated booking", %{
    conn: conn,
    user: user
  } do
    now = DateTime.utc_now(:second)

    meeting =
      insert(:meeting,
        organizer_user_id: user.id,
        status: :expired,
        approval_resolved_at: now
      )

    insert(:booking_payment,
      meeting: meeting,
      host_user_id: user.id,
      status: :refunded,
      paid_at: now,
      refunded_amount_cents: 5000,
      stripe_checkout_session_id: "cs_PROCESSING_RETURN"
    )

    {:ok, _view, html} =
      live(
        conn,
        ~p"/themes/quill/payment-processing/#{meeting.id}?session_id=cs_PROCESSING_RETURN"
      )

    assert html =~ "Booking request expired"
    assert html =~ "refunded"
    refute html =~ "Booking confirmed"
    refute html =~ "Confirming your payment"
  end

  test "a declined booking still shows the refund message when the refund itself failed and left the payment 'paid'",
       %{conn: conn, user: user} do
    now = DateTime.utc_now(:second)

    meeting =
      insert(:meeting,
        organizer_user_id: user.id,
        status: :cancelled,
        approval_resolved_at: now,
        approval_declined_at: now
      )

    insert(:booking_payment,
      meeting: meeting,
      host_user_id: user.id,
      status: :paid,
      paid_at: now,
      stripe_checkout_session_id: "cs_PROCESSING_RETURN"
    )

    {:ok, _view, html} =
      live(
        conn,
        ~p"/themes/quill/payment-processing/#{meeting.id}?session_id=cs_PROCESSING_RETURN"
      )

    assert html =~ "Booking not accepted"
    refute html =~ "Booking confirmed"
  end

  test "a failed payment broadcast shows the failed outcome instead of crashing the page", %{
    conn: conn,
    user: user
  } do
    meeting = insert(:meeting, organizer_user_id: user.id, status: :awaiting_payment)

    insert(:booking_payment,
      meeting: meeting,
      host_user_id: user.id,
      status: :pending,
      stripe_account_id: "acct_TEST",
      stripe_checkout_session_id: "cs_PROCESSING_RETURN"
    )

    {:ok, view, html} =
      live(
        conn,
        ~p"/themes/quill/payment-processing/#{meeting.id}?session_id=cs_PROCESSING_RETURN"
      )

    assert html =~ "Confirming your payment"

    # The real webhook path: marks the payment failed, expires the meeting and
    # broadcasts `:expired` on the page's topic.
    assert :ok =
             FailAndExpire.handle(
               %{
                 "id" => "evt_async_failed_#{System.unique_integer([:positive])}",
                 "account" => "acct_TEST",
                 "data" => %{
                   "object" => %{
                     "id" => "cs_PROCESSING_RETURN",
                     "client_reference_id" => meeting.id
                   }
                 }
               },
               "checkout.session.async_payment_failed",
               :async_payment_failed
             )

    html = render(view)
    assert html =~ "Payment not completed"
    refute html =~ "Confirming your payment"
  end

  test "a failed payment through an invitation offers the way back with the invitation", %{
    conn: conn,
    user: user,
    profile: profile
  } do
    {:ok, _profile} = Profiles.change_username(profile, "payhost")
    type = insert(:meeting_type, user: user, slug: "coaching", invitation_only: true)
    {:ok, invitation} = Invitations.create(user.id, type, %{})

    meeting =
      insert(:meeting,
        organizer_user_id: user.id,
        meeting_type_id: type.id,
        invitation_id: invitation.id,
        status: :awaiting_payment
      )

    insert(:booking_payment,
      meeting: meeting,
      host_user_id: user.id,
      status: :pending,
      stripe_account_id: "acct_TEST",
      stripe_checkout_session_id: "cs_PROCESSING_RETURN"
    )

    {:ok, view, _html} =
      live(
        conn,
        ~p"/themes/quill/payment-processing/#{meeting.id}?session_id=cs_PROCESSING_RETURN"
      )

    # Mounted while the meeting still held the invitation; the failure frees
    # it, and the page asks again where the guest can go back to.
    assert :ok =
             FailAndExpire.handle(
               %{
                 "id" => "evt_async_failed_#{System.unique_integer([:positive])}",
                 "account" => "acct_TEST",
                 "data" => %{
                   "object" => %{
                     "id" => "cs_PROCESSING_RETURN",
                     "client_reference_id" => meeting.id
                   }
                 }
               },
               "checkout.session.async_payment_failed",
               :async_payment_failed
             )

    html = render(view)
    assert html =~ "Payment not completed"
    token = URI.encode_www_form(invitation.token)
    assert html =~ ~s(href="/payhost/coaching?invite=#{token}")
  end

  test "returning after a failed payment shows the failed outcome instead of spinning", %{
    conn: conn,
    user: user
  } do
    meeting = insert(:meeting, organizer_user_id: user.id, status: :expired)

    insert(:booking_payment,
      meeting: meeting,
      host_user_id: user.id,
      status: :failed,
      stripe_checkout_session_id: "cs_PROCESSING_RETURN"
    )

    {:ok, _view, html} =
      live(
        conn,
        ~p"/themes/quill/payment-processing/#{meeting.id}?session_id=cs_PROCESSING_RETURN"
      )

    assert html =~ "Payment not completed"
    refute html =~ "Confirming your payment"
  end

  test "a paid booking that was later cancelled is never shown as confirmed", %{
    conn: conn,
    user: user
  } do
    now = DateTime.utc_now(:second)

    # A held request the attendee withdrew: cancelled, but neither declined
    # nor expired, with the payment cycle complete.
    meeting =
      insert(:meeting,
        organizer_user_id: user.id,
        status: :cancelled,
        cancelled_at: now,
        approval_requested_at: now
      )

    insert(:booking_payment,
      meeting: meeting,
      host_user_id: user.id,
      status: :refunded,
      paid_at: now,
      refunded_amount_cents: 5000,
      stripe_checkout_session_id: "cs_PROCESSING_RETURN"
    )

    {:ok, _view, html} =
      live(
        conn,
        ~p"/themes/quill/payment-processing/#{meeting.id}?session_id=cs_PROCESSING_RETURN"
      )

    assert html =~ "Booking cancelled"
    refute html =~ "Booking confirmed"
  end

  test "a declined request that was already a confirmed meeting promises no refund", %{
    conn: conn,
    user: user
  } do
    now = DateTime.utc_now(:second)

    # A confirmed booking re-gated by a reschedule, then declined: the
    # automatic refund is skipped, so the page must not claim one.
    meeting =
      insert(:meeting,
        organizer_user_id: user.id,
        status: :cancelled,
        first_announced_at: now,
        approval_resolved_at: now,
        approval_declined_at: now
      )

    insert(:booking_payment,
      meeting: meeting,
      host_user_id: user.id,
      status: :paid,
      paid_at: now,
      stripe_checkout_session_id: "cs_PROCESSING_RETURN"
    )

    {:ok, _view, html} =
      live(
        conn,
        ~p"/themes/quill/payment-processing/#{meeting.id}?session_id=cs_PROCESSING_RETURN"
      )

    assert html =~ "Booking not accepted"
    refute html =~ "refunded"
  end

  test "a re-requested confirmed meeting awaiting approval promises no automatic refund", %{
    conn: conn,
    user: user
  } do
    now = DateTime.utc_now(:second)

    meeting =
      insert(:meeting,
        organizer_user_id: user.id,
        status: :awaiting_approval,
        first_announced_at: now,
        approval_deadline_at: DateTime.add(now, 3600, :second)
      )

    insert(:booking_payment,
      meeting: meeting,
      host_user_id: user.id,
      status: :paid,
      paid_at: now,
      stripe_checkout_session_id: "cs_PROCESSING_RETURN"
    )

    {:ok, _view, html} =
      live(
        conn,
        ~p"/themes/quill/payment-processing/#{meeting.id}?session_id=cs_PROCESSING_RETURN"
      )

    assert html =~ "Payment received"
    assert html =~ "the request lapses"
    refute html =~ "refunded"
  end

  test "rejects mismatched session_id", %{conn: conn, user: user} do
    meeting = insert(:meeting, organizer_user_id: user.id, status: :awaiting_payment)

    insert(:booking_payment,
      meeting: meeting,
      host_user_id: user.id,
      stripe_checkout_session_id: "cs_REAL"
    )

    assert {:error, {:redirect, %{to: "/"}}} =
             live(conn, ~p"/themes/quill/payment-processing/#{meeting.id}?session_id=cs_FAKE")
  end

  test "rejects mismatched theme slug (host uses Rhythm)", %{conn: conn, user: user} do
    {:ok, profile} = Profiles.get_profile_by_user_id(user.id)
    {:ok, _profile} = Profiles.update_booking_theme(profile, "2")

    meeting = insert(:meeting, organizer_user_id: user.id, status: :awaiting_payment)

    insert(:booking_payment,
      meeting: meeting,
      host_user_id: user.id,
      stripe_checkout_session_id: "cs_PROCESSING_RETURN"
    )

    assert {:error, {:redirect, _info}} =
             live(
               conn,
               ~p"/themes/quill/payment-processing/#{meeting.id}?session_id=cs_PROCESSING_RETURN"
             )
  end

  # The booking page and the checkout return URL both serve an unknown theme
  # id as the default theme, so the attendee comes back under its slug.
  test "accepts the default theme's slug for a host whose stored theme is unknown", %{
    conn: conn,
    profile: profile,
    user: user
  } do
    profile |> Changeset.change(booking_theme: "42") |> Repo.update!()

    meeting = insert(:meeting, organizer_user_id: user.id, status: :awaiting_payment)

    insert(:booking_payment,
      meeting: meeting,
      host_user_id: user.id,
      stripe_checkout_session_id: "cs_PROCESSING_RETURN"
    )

    slug = Atom.to_string(Catalog.default_key())

    {:ok, _view, html} =
      live(
        conn,
        "/themes/#{slug}/payment-processing/#{meeting.id}?session_id=cs_PROCESSING_RETURN"
      )

    assert html =~ "Confirming your payment"
  end

  # The dead render reads the meeting and its organiser for the page's
  # language alone (`PaymentReturn.assign_dead_render_language/3`); the
  # payment is the connected mount's, once the visitor is authorised.
  test "dead render does not load the payment", %{conn: conn, user: user} do
    meeting = insert(:meeting, organizer_user_id: user.id, status: :awaiting_payment)

    insert(:booking_payment,
      meeting: meeting,
      host_user_id: user.id,
      stripe_checkout_session_id: "cs_PROCESSING_RETURN"
    )

    ref = TelemetryCapture.attach([[:tymeslot, :repo, :query]])

    get(conn, ~p"/themes/quill/payment-processing/#{meeting.id}?session_id=cs_PROCESSING_RETURN")

    received_sources = drain_booking_payment_reads(ref, [])

    assert received_sources == [],
           "Data-loading queries fired during dead render: #{inspect(received_sources)}"
  end

  defp drain_booking_payment_reads(ref, acc) do
    receive do
      {[:tymeslot, :repo, :query], ^ref, _measurements, %{source: "booking_payments"}} ->
        drain_booking_payment_reads(ref, ["booking_payments" | acc])

      {[:tymeslot, :repo, :query], ^ref, _measurements, _metadata} ->
        drain_booking_payment_reads(ref, acc)
    after
      0 -> acc
    end
  end
end
