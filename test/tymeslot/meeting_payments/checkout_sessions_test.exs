defmodule Tymeslot.MeetingPayments.CheckoutSessionsTest do
  use Tymeslot.DataCase, async: true

  import Tymeslot.ConfigTestHelpers

  @moduletag :database
  @moduletag :payments

  alias Ecto.Changeset
  alias Ecto.UUID
  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Stripe.Error, as: StripeError
  alias Tymeslot.MeetingPayments
  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.Checkout
  alias Tymeslot.MeetingPayments.CheckoutSessions
  alias Tymeslot.MeetingPayments.ConnectAccountQueries
  alias Tymeslot.MeetingPayments.SeatPaymentQueries
  alias Tymeslot.Profiles
  alias Tymeslot.SignedToken
  alias Tymeslot.StripeFixtures
  alias Tymeslot.StripeStub
  alias Tymeslot.Test.ClockHelpers
  alias Tymeslot.Themes.Catalog
  alias TymeslotWeb.Endpoint

  setup do
    # Checkout enforces server-side :meeting_payments access. Pin Core's default
    # checker (a downstream overlay's test env otherwise merges in a
    # subscription checker, which refuses a bare user) and
    # enable the Core opt-in flag so the host is permitted to take payments in
    # these tests.
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      meeting_payments_enabled: true
    )

    user = insert(:user)
    {:ok, profile} = Profiles.get_or_create_profile(user.id)
    {:ok, _profile} = Profiles.update_booking_theme(profile, "1")

    insert(:connect_account,
      user: user,
      provider_account_id: "acct_HOST",
      default_currency: "eur",
      charges_enabled: true
    )

    meeting_type =
      insert(:meeting_type,
        user: user,
        name: "Consult",
        payment_required: true,
        price_cents: 5000
      )

    %{user: user, meeting_type: meeting_type}
  end

  describe "create_session_for_booking/1" do
    test "creates session with correct application_fee, currency, theme slug, and snapshot",
         %{user: user, meeting_type: mt} do
      with_scoped_config(:tymeslot, :payment_application_fee_bp, 50)

      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          meeting_type_ref: mt,
          attendee_email: "alice@example.com",
          attendee_name: "Alice",
          attendee_locale: "en",
          status: :awaiting_payment
        )

      StripeStub.expect(
        :create_checkout_session,
        StripeFixtures.object("checkout_session_payment", %{
          "id" => "cs_TEST",
          "url" => "https://checkout.stripe.com/cs_TEST"
        })
      )

      assert {:ok, %{checkout_url: url, booking_payment: bp}} =
               CheckoutSessions.create_session_for_booking(meeting)

      assert [%{headers: headers, form: form}] = StripeStub.requests(:create_checkout_session)
      assert headers["stripe-account"] == "acct_HOST"
      assert headers["idempotency-key"] == "tymeslot:checkout:#{meeting.id}"
      assert hd(form["line_items"])["price_data"]["currency"] == "eur"
      assert hd(form["line_items"])["price_data"]["unit_amount"] == "5000"
      assert form["payment_intent_data"]["application_fee_amount"] == "25"
      assert form["success_url"] =~ "/themes/quill/payment-processing/#{meeting.id}"
      assert form["success_url"] =~ "session_id={CHECKOUT_SESSION_ID}"
      assert form["cancel_url"] =~ "/themes/quill/payment-cancelled/#{meeting.id}"
      assert form["client_reference_id"] == meeting.id
      # Checkout Sessions must NOT carry `automatic_payment_methods` (a
      # PaymentIntent-only param Stripe rejects); methods come from the
      # dashboard config when the param is omitted.
      refute Map.has_key?(form, "automatic_payment_methods")
      assert form["customer_email"] == "alice@example.com"
      assert form["locale"] == "en"

      assert url =~ "checkout.stripe.com"
      assert bp.amount_cents == 5000
      assert bp.application_fee_cents == 25
      assert bp.currency == "eur"
      assert bp.attendee_email == "alice@example.com"
      assert bp.host_user_id == user.id
      assert bp.host_email == user.email
      assert bp.meeting_type_name == "Consult"
      assert bp.booking_theme_id == "1"
      assert bp.provider == :stripe
      assert bp.provider_account_id == "acct_HOST"
      assert bp.provider_checkout_id == "cs_TEST"
      # Stripe makes the PaymentIntent only once the booker submits the session.
      assert bp.provider_payment_id == nil
      assert bp.status == :pending
    end

    # The emails built from the snapshot greet and name the host by it, and a
    # host's display name is usually on their profile, not the account.
    test "snapshots the host's profile name when the account has none",
         %{user: user, meeting_type: mt} do
      user = user |> Changeset.change(name: nil) |> Repo.update!()
      {:ok, profile} = Profiles.get_or_create_profile(user.id)
      {:ok, _profile} = Profiles.update_full_name(profile, "Bob Host")

      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          meeting_type_ref: mt,
          attendee_email: "alice@example.com",
          status: :awaiting_payment
        )

      StripeStub.expect(
        :create_checkout_session,
        StripeFixtures.object("checkout_session_payment", %{"id" => "cs_TEST_NAME"})
      )

      assert {:ok, %{booking_payment: bp}} = CheckoutSessions.create_session_for_booking(meeting)
      assert bp.host_name == "Bob Host"
    end

    test "returns :payments_unavailable when host has no charges-enabled account",
         %{user: user, meeting_type: mt} do
      # Manually disable charges via direct query
      account = ConnectAccountQueries.live_for_user(user.id)

      {:ok, _disabled} =
        ConnectAccountQueries.update(account, %{
          charges_enabled: false
        })

      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          meeting_type_ref: mt,
          attendee_email: "alice@example.com",
          status: :awaiting_payment
        )

      assert {:error, :payments_unavailable} =
               CheckoutSessions.create_session_for_booking(meeting)
    end

    test "refuses a meeting type that is no longer paid, such as after a currency change",
         %{user: user, meeting_type: mt} do
      {:ok, :reset} =
        MeetingPayments.change_default_currency(
          ConnectAccountQueries.live_for_user(user.id),
          "gbp"
        )

      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          meeting_type_ref: mt,
          attendee_email: "alice@example.com",
          status: :awaiting_payment
        )

      assert {:error, :payment_not_required} =
               CheckoutSessions.create_session_for_booking(meeting)

      refute BookingPaymentQueries.by_meeting_id(meeting.id)
    end

    test "refuses a host whose account currency would charge the stored price at the wrong scale",
         %{user: user, meeting_type: mt} do
      # An account opened before the allowlist was enforced, in a currency
      # counted in whole units; the changeset would refuse it now, so it is
      # written directly. A legacy currency counted in hundredths is charged
      # (see the booker journey in `LegacyCurrencyPaidBookingTest`).
      user.id
      |> ConnectAccountQueries.live_for_user()
      |> Changeset.change(default_currency: "jpy")
      |> Repo.update!()

      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          meeting_type_ref: mt,
          attendee_email: "alice@example.com",
          status: :awaiting_payment
        )

      assert {:error, :payments_unavailable} =
               CheckoutSessions.create_session_for_booking(meeting)

      refute BookingPaymentQueries.by_meeting_id(meeting.id)
    end

    test "omits application_fee_amount from payment_intent_data when fee is zero",
         %{user: user, meeting_type: mt} do
      with_scoped_config(:tymeslot, :payment_application_fee_bp, 0)

      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          meeting_type_ref: mt,
          attendee_email: "bob@example.com",
          attendee_name: "Bob",
          attendee_locale: "en",
          status: :awaiting_payment
        )

      StripeStub.expect(
        :create_checkout_session,
        StripeFixtures.object("checkout_session_payment", %{
          "id" => "cs_ZERO_FEE",
          "url" => "https://checkout.stripe.com/cs_ZERO_FEE"
        })
      )

      assert {:ok, %{booking_payment: bp}} =
               CheckoutSessions.create_session_for_booking(meeting)

      assert [%{form: %{"payment_intent_data" => intent_data}}] =
               StripeStub.requests(:create_checkout_session)

      refute Map.has_key?(intent_data, "application_fee_amount")
      assert intent_data["metadata"]["meeting_id"] == meeting.id

      assert bp.application_fee_cents == 0
    end

    test "fails the payment when Stripe Checkout cannot be opened",
         %{user: user, meeting_type: mt} do
      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          meeting_type_ref: mt,
          attendee_email: "alice@example.com",
          status: :awaiting_payment
        )

      StripeStub.expect(:create_checkout_session, {:error_fixture, "api_error"})

      assert {:error, %StripeError{type: "api_error"}} =
               CheckoutSessions.create_session_for_booking(meeting)

      # The Stripe call runs outside any DB transaction, so the row inserted
      # before it is not rolled back.
      assert %{status: :failed, provider_checkout_id: nil} =
               BookingPaymentQueries.by_meeting_id(meeting.id)
    end

    test "fails the payment when the opened session cannot be attached to it",
         %{user: user, meeting_type: mt} do
      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          meeting_type_ref: mt,
          status: :awaiting_payment
        )

      # An id the payment cannot hold makes the write fail.
      StripeStub.expect(
        :create_checkout_session,
        StripeFixtures.object("checkout_session_payment", %{
          "id" => 1,
          "url" => "https://checkout.stripe.com/cs_UNATTACHED"
        })
      )

      assert {:error, %Changeset{}} = CheckoutSessions.create_session_for_booking(meeting)

      assert %{status: :failed, provider_checkout_id: nil} =
               BookingPaymentQueries.by_meeting_id(meeting.id)
    end

    # Stripe is asked to open the checkout outside any transaction, so the
    # host's account can leave before its id is attached.
    for {what, function} <- [
          {"disconnects Stripe", :disconnect},
          {"asks for their account to be deleted", :cancel_pending_checkouts}
        ] do
      test "sends nobody to pay when the host #{what} while the checkout opens", ctx do
        meeting = held_meeting(ctx, DateTime.add(Clock.utc_now(), 3, :day))

        open_while(fn -> apply(MeetingPayments, unquote(function), [ctx.user]) end)

        assert {:error, :payment_not_pending} =
                 CheckoutSessions.create_session_for_booking(meeting)

        assert %{status: :failed, provider_checkout_id: nil} =
                 BookingPaymentQueries.by_meeting_id(meeting.id)

        assert %{status: :expired} = Repo.reload!(meeting)
        assert_opened_checkout_expired()
      end

      test "frees a group seat when the host #{what} while its checkout opens", ctx do
        hold = held_seat(ctx, DateTime.add(Clock.utc_now(), 3, :day))

        open_while(fn -> apply(MeetingPayments, unquote(function), [ctx.user]) end)

        assert {:error, :payment_not_pending} =
                 CheckoutSessions.create_session_for_seat_hold(hold)

        assert %{status: :failed, provider_checkout_id: nil} =
                 SeatPaymentQueries.by_seat_hold_id(hold.id)

        assert %{status: :released} = Repo.reload!(hold)
        assert_opened_checkout_expired()
      end
    end

    test "rejects checkout when the host lacks :meeting_payments access",
         %{user: user, meeting_type: mt} do
      # Forged/raced booking: the host's plan lapsed (feature disabled) even
      # though Stripe still reports charges_enabled. No Stripe call must be made.
      with_scoped_config(:tymeslot, :meeting_payments_enabled, false)

      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          meeting_type_ref: mt,
          attendee_email: "alice@example.com",
          status: :awaiting_payment
        )

      assert {:error, :payments_unavailable} =
               CheckoutSessions.create_session_for_booking(meeting)

      refute BookingPaymentQueries.by_meeting_id(meeting.id)
    end
  end

  # Stripe documents 30 minutes from the session's creation as the least it
  # takes. The expiry is counted before the call, so it has to leave room for
  # the time the call takes to arrive.
  describe "session expiry" do
    test "a booking's session outlives Stripe's minimum when the call arrives", %{
      user: user,
      meeting_type: mt
    } do
      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          meeting_type_ref: mt,
          status: :awaiting_payment
        )

      StripeStub.expect(
        :create_checkout_session,
        StripeFixtures.object("checkout_session_payment", %{
          "id" => "cs_ONE",
          "url" => "https://checkout.stripe.com/cs_ONE"
        })
      )

      assert {:ok, _result} = CheckoutSessions.create_session_for_booking(meeting)

      assert [%{form: %{"expires_at" => expires_at}}] =
               StripeStub.requests(:create_checkout_session)

      assert_outlives_stripes_minimum(expires_at)
    end

    test "a series' session outlives Stripe's minimum when the call arrives", %{
      user: user,
      meeting_type: mt
    } do
      series =
        insert(:booking_series,
          organizer_user: nil,
          organizer_user_id: user.id,
          unit_price_cents: 5000
        )

      for position <- 1..2 do
        insert(:meeting,
          organizer_user_id: user.id,
          meeting_type_ref: mt,
          status: :awaiting_payment,
          series_id: series.id,
          series_position: position
        )
      end

      StripeStub.expect(
        :create_checkout_session,
        StripeFixtures.object("checkout_session_payment", %{
          "id" => "cs_SERIES",
          "url" => "https://checkout.stripe.com/cs_SERIES"
        })
      )

      assert {:ok, _result} = CheckoutSessions.create_session_for_series(series)

      assert [%{form: %{"expires_at" => expires_at, "line_items" => line_items}}] =
               StripeStub.requests(:create_checkout_session)

      assert [%{"quantity" => "2"}] = line_items
      assert_outlives_stripes_minimum(expires_at)
    end
  end

  # Above Stripe's 30-minute minimum, and below the 35 minutes after which a
  # retired account is revoked, which must not cut off a checkout still open.
  defp assert_outlives_stripes_minimum(expires_at) do
    seconds = String.to_integer(expires_at) - System.os_time(:second)
    assert seconds > 30 * 60
    assert seconds < 35 * 60
  end

  describe "payment methods that take days to settle" do
    @slow_methods ~w(acss_debit au_becs_debit bacs_debit nz_bank_account sepa_debit
                     us_bank_account boleto konbini multibanco oxxo pay_by_bank)

    setup do
      now = ~U[2027-03-01 09:00:00Z]
      ClockHelpers.freeze_clock(now)
      two_weeks = DateTime.add(now, 14, :day)

      %{two_weeks: two_weeks, later: DateTime.add(two_weeks, 1, :minute)}
    end

    test "are left out of the checkout of a meeting within 14 days", ctx do
      assert excluded_for_booking(ctx, ctx.two_weeks) == @slow_methods
    end

    test "are offered for a meeting more than 14 days away", ctx do
      assert excluded_for_booking(ctx, ctx.later) == nil
    end

    test "are left out for a series whose first session alone is within 14 days", ctx do
      assert excluded_for_series(ctx, ctx.two_weeks) == @slow_methods
    end

    test "are offered for a series starting more than 14 days away", ctx do
      assert excluded_for_series(ctx, ctx.later) == nil
    end

    test "are left out for a group seat within 14 days, and offered for a later one", ctx do
      assert excluded_for_seat(ctx, ctx.two_weeks) == @slow_methods
      assert excluded_for_seat(ctx, ctx.later) == nil
    end
  end

  describe "Stripe return URLs" do
    # Stripe keeps these URLs on every Checkout Session it creates, so a
    # session opened before a deploy still returns to them after it. Their
    # path and query are a contract with in-flight sessions and must never
    # change shape, whatever serves them.
    for {key, %{id: theme_id}} <- Catalog.all() do
      test "keep the exact #{key} success and cancel URL shape",
           %{user: user, meeting_type: mt} do
        {:ok, profile} = Profiles.get_profile_by_user_id(user.id)
        {:ok, _profile} = Profiles.update_booking_theme(profile, unquote(theme_id))

        meeting =
          insert(:meeting,
            organizer_user_id: user.id,
            meeting_type_ref: mt,
            attendee_email: "alice@example.com",
            attendee_name: "Alice",
            attendee_locale: "en",
            status: :awaiting_payment
          )

        slug = unquote(Atom.to_string(key))
        origin = Endpoint.url()

        StripeStub.expect(
          :create_checkout_session,
          StripeFixtures.object("checkout_session_payment", %{
            "id" => "cs_URL",
            "url" => "https://checkout.stripe.com/cs_URL"
          })
        )

        assert {:ok, %{checkout_url: "https://checkout.stripe.com/cs_URL"}} =
                 CheckoutSessions.create_session_for_booking(meeting)

        assert [%{form: %{"success_url" => success_url, "cancel_url" => cancel_url}}] =
                 StripeStub.requests(:create_checkout_session)

        success = URI.parse(success_url)
        assert String.starts_with?(success_url, origin <> "/")
        assert success.path == "/themes/#{slug}/payment-processing/#{meeting.id}"
        assert success.query == "session_id={CHECKOUT_SESSION_ID}"

        cancel = URI.parse(cancel_url)
        assert String.starts_with?(cancel_url, origin <> "/")
        assert cancel.path == "/themes/#{slug}/payment-cancelled/#{meeting.id}"
        # Stripe fills `{CHECKOUT_SESSION_ID}` in only on the success URL,
        # so the cancel URL carries the guest's proof of its own.
        assert %{"return_token" => token} = URI.decode_query(cancel.query)
        assert map_size(URI.decode_query(cancel.query)) == 1
        assert Checkout.returned_from_checkout?(meeting.id, token)
      end
    end
  end

  describe "returned_from_checkout?/2" do
    test "holds only for a return token signed for that meeting" do
      meeting_id = UUID.generate()
      token = SignedToken.sign(:checkout_return, meeting_id)

      assert CheckoutSessions.returned_from_checkout?(meeting_id, token)
      refute CheckoutSessions.returned_from_checkout?(UUID.generate(), token)
      refute CheckoutSessions.returned_from_checkout?(meeting_id, token <> "x")
      refute CheckoutSessions.returned_from_checkout?(meeting_id, nil)

      # A token signed for another purpose over the same id is no proof.
      refute CheckoutSessions.returned_from_checkout?(
               meeting_id,
               SignedToken.sign(:booking_preview, meeting_id)
             )
    end
  end

  describe "abandon_checkout/1" do
    setup %{user: user, meeting_type: mt} do
      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          meeting_type_ref: mt,
          status: :awaiting_payment
        )

      %{meeting: meeting}
    end

    test "expires the open Stripe session on the host's connected account", %{
      user: user,
      meeting: meeting
    } do
      insert(:booking_payment,
        meeting: meeting,
        host_user_id: user.id,
        provider_account_id: "acct_HOST",
        provider_checkout_id: "cs_OPEN"
      )

      StripeStub.expect(
        :expire_checkout_session,
        StripeFixtures.object("checkout_session_expired", %{"id" => "cs_OPEN"})
      )

      assert :ok = CheckoutSessions.abandon_checkout(meeting.id)

      assert [%{path: "/v1/checkout/sessions/cs_OPEN/expire", headers: headers}] =
               StripeStub.requests(:expire_checkout_session)

      assert headers["stripe-account"] == "acct_HOST"

      # The local hold is left to the `checkout.session.expired` webhook.
      assert BookingPaymentQueries.by_meeting_id(meeting.id).status == :pending
    end

    test "returns Stripe's refusal, such as for a session it already completed", %{
      user: user,
      meeting: meeting
    } do
      insert(:booking_payment,
        meeting: meeting,
        host_user_id: user.id,
        provider_checkout_id: "cs_DONE"
      )

      StripeStub.expect(
        :expire_checkout_session,
        {:error_fixture, "invalid_request_error"}
      )

      assert {:error, %StripeError{type: "invalid_request_error"}} =
               CheckoutSessions.abandon_checkout(meeting.id)

      assert [%{path: "/v1/checkout/sessions/cs_DONE/expire"}] =
               StripeStub.requests(:expire_checkout_session)
    end

    test "calls Stripe for nothing that is not an open checkout", %{user: user, meeting: meeting} do
      # No payment row at all.
      assert :ok = CheckoutSessions.abandon_checkout(meeting.id)

      insert(:booking_payment,
        meeting: meeting,
        host_user_id: user.id,
        status: :paid,
        provider_checkout_id: "cs_PAID"
      )

      # No Stripe stub: any request fails the test.
      assert :ok = CheckoutSessions.abandon_checkout(meeting.id)
    end
  end

  defp excluded_for_booking(ctx, start_time) do
    meeting = held_meeting(ctx, start_time)
    excluded(fn -> CheckoutSessions.create_session_for_booking(meeting) end)
  end

  defp excluded_for_series(ctx, start_time) do
    series =
      insert(:booking_series,
        organizer_user: nil,
        organizer_user_id: ctx.user.id,
        unit_price_cents: 5000
      )

    for position <- 1..2 do
      held_meeting(ctx, DateTime.add(start_time, 7 * (position - 1), :day),
        series_id: series.id,
        series_position: position
      )
    end

    excluded(fn -> CheckoutSessions.create_session_for_series(series) end)
  end

  # Has Stripe open the checkout only once `meanwhile` has run.
  defp open_while(meanwhile) do
    StripeStub.expect(:create_checkout_session, fn _request ->
      assert {:ok, _result} = meanwhile.()

      StripeFixtures.object("checkout_session_payment", %{
        "id" => "cs_TOO_LATE",
        "url" => "https://checkout.stripe.com/cs_TOO_LATE"
      })
    end)

    StripeStub.expect(
      :expire_checkout_session,
      StripeFixtures.object("checkout_session_expired", %{"id" => "cs_TOO_LATE"})
    )
  end

  defp assert_opened_checkout_expired do
    assert [
             %{
               path: "/v1/checkout/sessions/cs_TOO_LATE/expire",
               headers: %{"stripe-account" => "acct_HOST"}
             }
           ] = StripeStub.requests(:expire_checkout_session)
  end

  defp excluded_for_seat(ctx, start_time) do
    hold = held_seat(ctx, start_time)
    excluded(fn -> CheckoutSessions.create_session_for_seat_hold(hold) end)
  end

  defp held_seat(ctx, start_time) do
    meeting =
      insert(:group_meeting,
        organizer_user_id: ctx.user.id,
        meeting_type_ref: ctx.meeting_type,
        start_time: start_time,
        end_time: DateTime.add(start_time, 30, :minute),
        capacity: 4,
        status: :awaiting_payment
      )

    insert(:seat_hold,
      meeting: meeting,
      email: "seat@example.com",
      expires_at: DateTime.add(Clock.utc_now(), 35, :minute)
    )
  end

  defp held_meeting(ctx, start_time, attrs \\ []) do
    insert(
      :meeting,
      [
        organizer_user_id: ctx.user.id,
        meeting_type_ref: ctx.meeting_type,
        start_time: start_time,
        end_time: DateTime.add(start_time, 30, :minute),
        status: :awaiting_payment
      ] ++ attrs
    )
  end

  # The methods the checkout `open` sends asks Stripe to leave out, nil when
  # it asks for none.
  defp excluded(open) do
    session_id = "cs_EXCLUDED_#{System.unique_integer([:positive])}"

    StripeStub.expect(
      :create_checkout_session,
      StripeFixtures.object("checkout_session_payment", %{
        "id" => session_id,
        "url" => "https://checkout.stripe.com/#{session_id}"
      })
    )

    assert {:ok, _result} = open.()
    %{form: form} = :create_checkout_session |> StripeStub.requests() |> List.last()
    form["excluded_payment_method_types"]
  end
end
