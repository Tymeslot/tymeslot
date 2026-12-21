defmodule Tymeslot.Bookings.GuestBudgetTest do
  @moduledoc """
  The host's sending budget on the guests a visitor brings to a booking
  (`Tymeslot.Bookings.GuestBudget`): only the guests are charged, never the
  booker; a booking that counts as it is made is charged then; and one that
  waits for payment or verification is only checked for room as it is made,
  and charged once it is confirmed, whatever the budget says by then. One
  waiting for verification takes up that room while it is held.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :security
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers, only: [create_always_bookable_profile: 1]
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.SeatCheckoutTestHelpers
  import Tymeslot.StripeConnectTestHelpers, only: [enable_meeting_payments: 1]

  alias Ecto.Changeset
  alias Tymeslot.AccountLimits.SendingBudget.RefusedBookings
  alias Tymeslot.Bookings.Create
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionCompleted
  alias Tymeslot.Meetings.EmailVerification
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.StripeFixtures
  alias Tymeslot.StripeStub
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.EmailWorker

  @guests ["guest1@example.com", "guest2@example.com"]

  setup :verify_on_exit!

  setup do
    TestMocks.stub_no_calendar_events()

    stub(Tymeslot.CalendarMock, :get_booking_integration_info, fn _context ->
      {:error, :no_integration}
    end)

    %{user: user} = create_always_bookable_profile(timezone: "Europe/Berlin")
    %{user: user}
  end

  defp room(user), do: RateLimiter.remaining(:sending_budget_new, user.id)

  defp spend_all(user), do: assert(:ok = RateLimiter.consume(:sending_budget_new, user.id, 30))

  defp guest_type(user, attrs \\ []) do
    insert(
      :meeting_type,
      Keyword.merge(
        [user: user, allow_guests: true, is_active: true, duration_minutes: 60],
        attrs
      )
    )
  end

  # The booker's own address is among the guests typed, and is never one.
  defp book(user, type, guests, days_ahead \\ 1) do
    Create.execute(
      %{
        date: Date.add(Date.utc_today(), days_ahead),
        time: "14:00",
        duration: "60min",
        user_timezone: "Europe/Berlin",
        organizer_user_id: user.id,
        meeting_type_id: type.id,
        guest_emails: guests
      },
      %{"name" => "Booker", "email" => "booker@example.com", "message" => ""}
    )
  end

  describe "a booking that counts as it is made" do
    test "charges its guests, and only them, as it is made", %{user: user} do
      assert {:ok, _meeting} = book(user, guest_type(user), ["booker@example.com" | @guests])

      assert room(user) == 28
      assert RateLimiter.remaining(:first_contact_recipient_new, "booker@example.com") == 5
    end

    test "with no guests is made at a spent budget", %{user: user} do
      spend_all(user)

      assert {:ok, _meeting} = book(user, guest_type(user), [])
    end

    test "with guests is refused at a spent budget, and the host is told", %{user: user} do
      spend_all(user)

      assert {:error, _guests_over_sending_limit} = book(user, guest_type(user), @guests)

      assert %{count: 1} = RefusedBookings.notice(user.id)

      assert_enqueued(
        worker: EmailWorker,
        args: %{"action" => "send_bookings_refused_by_sending_limit", "user_id" => user.id}
      )
    end

    test "with a guest whose own address is full is refused, and the host is not told", %{
      user: user
    } do
      assert :ok = RateLimiter.consume(:first_contact_recipient_new, "guest1@example.com", 5)

      assert {:error, _guests_over_sending_limit} = book(user, guest_type(user), @guests)

      assert room(user) == 30
      assert RefusedBookings.notice(user.id) == nil

      refute_enqueued(
        worker: EmailWorker,
        args: %{"action" => "send_bookings_refused_by_sending_limit", "user_id" => user.id}
      )
    end

    test "gives its charge back when it is not made after all", %{user: user} do
      JobRefusal.refuse_inserts(JobRefusal.worker(EmailWorker), :simulated_failure)

      assert {:error, _reason} = book(user, guest_type(user), @guests)

      assert room(user) == 30
      assert RateLimiter.remaining(:first_contact_recipient_new, "guest1@example.com") == 5
      assert RateLimiter.remaining(:first_contact_recipient_new, "guest2@example.com") == 5
    end
  end

  describe "a booking waiting for its booker to verify their address" do
    setup %{user: user}, do: %{type: guest_type(user, requires_email_verification: true)}

    test "charges nothing as it is made, and its guests once verified", %{user: user, type: type} do
      assert {:ok, %{status: :awaiting_verification} = meeting} = book(user, type, @guests)

      assert room(user) == 30
      assert RateLimiter.remaining(:first_contact_recipient_new, "guest1@example.com") == 5

      assert {:ok, :verified, _verified} = EmailVerification.verify(meeting)

      assert room(user) == 28
      assert RateLimiter.remaining(:first_contact_recipient_new, "guest1@example.com") == 4
    end

    test "is refused as it is made when its guests would not fit", %{user: user, type: type} do
      assert :ok = RateLimiter.consume(:sending_budget_new, user.id, 29)

      assert {:error, _guests_over_sending_limit} = book(user, type, @guests)
      assert room(user) == 1
    end

    test "is confirmed with its guests though the budget was spent meanwhile", %{
      user: user,
      type: type
    } do
      assert {:ok, meeting} = book(user, type, @guests)
      spend_all(user)

      assert {:ok, :verified, _verified} = EmailVerification.verify(meeting)
      assert room(user) == 0
    end

    test "takes up room in the host's budget while it is held", %{user: user, type: type} do
      assert :ok = RateLimiter.consume(:sending_budget_new, user.id, 27)
      assert {:ok, held} = book(user, type, @guests)

      others = ["guest3@example.com", "guest4@example.com"]
      assert {:error, :guests_over_sending_limit} = book(user, type, others, 2)
      assert {:error, :guests_over_sending_limit} = book(user, guest_type(user), others, 2)
      assert {:ok, _without_guests} = book(user, type, [], 2)

      # Nothing is spent, so there is nothing to tell the host.
      assert RefusedBookings.notice(user.id) == nil

      # Released, it gives its room back.
      assert {:ok, _released} = EmailVerification.release(held)
      assert {:ok, _meeting} = book(user, type, others, 3)
    end

    test "takes up room in its guests' own limits, whoever the host is", %{
      user: user,
      type: type
    } do
      assert :ok = RateLimiter.consume(:first_contact_recipient_new, "guest1@example.com", 4)
      assert {:ok, _held} = book(user, type, ["guest1@example.com"])

      %{user: other} = create_always_bookable_profile(timezone: "Europe/Berlin")
      other_type = guest_type(other, requires_email_verification: true)

      assert {:error, :guests_over_sending_limit} =
               book(other, other_type, ["guest1@example.com"])

      assert {:ok, _meeting} = book(other, other_type, ["guest2@example.com"])
    end

    test "takes up no room once past its deadline", %{user: user, type: type} do
      assert :ok = RateLimiter.consume(:sending_budget_new, user.id, 28)
      assert {:ok, held} = book(user, type, @guests)

      held
      |> Changeset.change(
        verification_deadline_at: DateTime.add(DateTime.utc_now(:second), -1, :minute)
      )
      |> Repo.update!()

      assert {:ok, _meeting} = book(user, type, ["guest3@example.com", "guest4@example.com"], 2)
    end
  end

  describe "a seat waiting for its booker to verify their address" do
    test "charges nothing as it is held, and its guests once verified", %{user: user} do
      type = guest_type(user, max_participants: 5, requires_email_verification: true)

      assert {:ok, slot} = book(user, type, @guests)
      assert room(user) == 30

      seat = Repo.get_by!(ParticipantSchema, meeting_id: slot.id)
      assert {:ok, :verified, _slot} = EmailVerification.verify_seat(seat)

      assert room(user) == 28
    end

    test "takes up room while it is held, and none beside its charge once verified", %{
      user: user
    } do
      type = guest_type(user, max_participants: 5, requires_email_verification: true)
      others = ["guest3@example.com", "guest4@example.com"]

      assert :ok = RateLimiter.consume(:sending_budget_new, user.id, 26)
      assert {:ok, slot} = book(user, type, @guests)

      assert {:error, :guests_over_sending_limit} =
               book(user, type, ["g5@example.com" | others], 2)

      seat = Repo.get_by!(ParticipantSchema, meeting_id: slot.id)
      assert {:ok, :verified, _slot} = EmailVerification.verify_seat(seat)

      assert room(user) == 2
      assert {:ok, _slot} = book(user, type, others, 2)
    end
  end

  describe "a seat waiting for payment" do
    setup [:enable_meeting_payments, :seat_host]

    test "charges its guests once paid", ctx do
      {_hold, payment} =
        held_seat(ctx, slot(ctx),
          email: "booker@example.com",
          seats: 3,
          guests: Enum.map(@guests, &%{"email" => &1})
        )

      assert room(ctx.user) == 30

      assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_seat_budget", payment))

      assert room(ctx.user) == 28
      assert RateLimiter.remaining(:first_contact_recipient_new, "guest1@example.com") == 4
    end
  end

  describe "a booking waiting for payment" do
    setup %{user: user} do
      with_scoped_config(:tymeslot,
        feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
        meeting_payments_enabled: true
      )

      insert(:connect_account,
        user: user,
        provider_account_id: "acct_GUEST_BUDGET",
        default_currency: "eur",
        charges_enabled: true
      )

      StripeStub.expect(:create_checkout_session, 1, fn _request ->
        StripeFixtures.object("checkout_session_payment", %{
          "id" => "cs_GUEST_BUDGET",
          "url" => "https://checkout.stripe.com/cs_GUEST_BUDGET"
        })
      end)

      %{type: guest_type(user, payment_required: true, price_cents: 5000)}
    end

    test "charges nothing as it is made, and its guests once paid", %{user: user, type: type} do
      assert {:ok, :payment_required, %{meeting: meeting}} = book(user, type, @guests)
      assert room(user) == 30

      assert :ok = CheckoutSessionCompleted.handle(completed(meeting))

      assert room(user) == 28
      assert RateLimiter.remaining(:first_contact_recipient_new, "guest2@example.com") == 4
    end

    test "charges nothing when abandoned", %{user: user, type: type} do
      assert {:ok, :payment_required, _held} = book(user, type, @guests)

      assert room(user) == 30
      assert RateLimiter.remaining(:first_contact_recipient_new, "guest2@example.com") == 5
    end
  end

  defp completed(meeting) do
    %{
      "id" => "evt_GUEST_BUDGET",
      "account" => "acct_GUEST_BUDGET",
      "type" => "checkout.session.completed",
      "created" => System.os_time(:second),
      "data" => %{
        "object" => %{
          "id" => "cs_GUEST_BUDGET",
          "client_reference_id" => meeting.id,
          "payment_status" => "paid",
          "amount_total" => 5000,
          "currency" => "eur"
        }
      }
    }
  end
end
