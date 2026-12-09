defmodule Tymeslot.SeatCheckoutTestHelpers do
  @moduledoc """
  A host selling paid seats on a group meeting type, the seats held on it,
  and the `checkout.session.completed` event Stripe delivers for one. Shared
  by the `seat_checkout_completed_*_test.exs` files.
  """

  import Tymeslot.Factory

  alias Tymeslot.MeetingPayments.RefundQueries
  alias Tymeslot.StripeWebhookFixtures
  alias Tymeslot.Test.EnqueuedJobs
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker

  @account "acct_SEAT_HOST"
  @seat_price 2500

  @doc "The connected account every seat is charged on."
  @spec account() :: String.t()
  def account, do: @account

  @doc "One seat's price, in cents (EUR)."
  @spec seat_price() :: pos_integer()
  def seat_price, do: @seat_price

  @doc """
  `setup` callback: a host with a paid group type and a charges-enabled
  connected account, and the start time its slots share.
  """
  @spec seat_host(map()) :: map()
  def seat_host(_context) do
    # A slot rebuilt for a late payment asks for the type's calendar; these
    # hosts have none.
    Mox.stub(Tymeslot.CalendarMock, :get_booking_integration_info, fn _context ->
      {:error, :no_integration}
    end)

    user = insert(:user)
    _profile = insert(:profile, user: user)

    meeting_type =
      insert(:meeting_type,
        user: user,
        name: "Group Class",
        max_participants: 4,
        payment_required: true,
        price_cents: @seat_price
      )

    # A late payment takes a new meeting only on a type taking payments now.
    insert(:connect_account,
      user: user,
      stripe_account_id: @account,
      default_currency: "eur",
      charges_enabled: true
    )

    start_time =
      DateTime.utc_now()
      |> DateTime.add(5, :day)
      |> then(&%{&1 | hour: 10, minute: 0, second: 0, microsecond: {0, 0}})

    %{user: user, meeting_type: meeting_type, start_time: start_time}
  end

  @doc "A group meeting of the host's type, awaiting payment unless `attrs` say otherwise."
  @spec slot(map(), keyword()) :: struct()
  def slot(ctx, attrs \\ []) do
    insert(
      :group_meeting,
      Keyword.merge(
        [
          organizer_user: ctx.user,
          meeting_type_ref: ctx.meeting_type,
          title: ctx.meeting_type.name,
          start_time: ctx.start_time,
          end_time: DateTime.add(ctx.start_time, 30, :minute),
          duration: 30,
          capacity: 4,
          status: :awaiting_payment
        ],
        attrs
      )
    )
  end

  @doc "A seat hold on `meeting` and the pending seat payment for it."
  @spec held_seat(map(), struct(), keyword(), keyword()) :: {struct(), struct()}
  def held_seat(ctx, meeting, hold_attrs, payment_attrs \\ []) do
    hold = insert(:seat_hold, Keyword.merge([meeting: meeting], hold_attrs))

    payment =
      insert(
        :booking_payment,
        Keyword.merge(
          [
            meeting: meeting,
            seat_hold_id: hold.id,
            seat_payment: true,
            seats: hold.seats,
            amount_cents: @seat_price * hold.seats,
            host_user_id: ctx.user.id,
            stripe_account_id: @account,
            stripe_checkout_session_id: "cs_seat_#{hold.id}"
          ],
          payment_attrs
        )
      )

    {hold, payment}
  end

  @doc "A hold that expired before its payment completed, its payment failed."
  @spec lapsed_seat(map(), struct(), String.t()) :: {struct(), struct()}
  def lapsed_seat(ctx, meeting, email) do
    held_seat(
      ctx,
      meeting,
      [email: email, status: :released, released_reason: :expired],
      status: :failed
    )
  end

  @doc """
  The shape Stripe delivers, from the recorded fixture, for this seat;
  `object` overrides fields of the checkout session.
  """
  @spec completed_event(String.t(), struct(), map()) :: map()
  def completed_event(event_id, payment, object \\ %{}) do
    "checkout.session.completed"
    |> StripeWebhookFixtures.event()
    |> Map.merge(%{"id" => event_id, "account" => @account})
    |> update_in(["data", "object"], fn session ->
      Map.merge(
        session,
        Map.merge(
          %{
            "id" => payment.stripe_checkout_session_id,
            "client_reference_id" => "seat_hold:" <> payment.seat_hold_id,
            "payment_intent" => "pi_#{payment.seat_hold_id}",
            "payment_status" => "paid",
            "amount_total" => payment.amount_cents,
            "currency" => payment.currency,
            "metadata" => %{"seat_hold_id" => payment.seat_hold_id}
          },
          object
        )
      )
    end)
  end

  @doc "The seat confirmation email jobs enqueued for `participant_id`."
  @spec seat_confirmations(struct(), String.t()) :: [struct()]
  def seat_confirmations(user, participant_id) do
    user
    |> EnqueuedJobs.for_user()
    |> Enum.filter(
      &(&1.worker == inspect(EmailWorker) and
          &1.args["action"] == "send_seat_confirmation_emails" and
          &1.args["participant_id"] == participant_id)
    )
  end

  @doc "The calendar event create jobs enqueued for `meeting_id`."
  @spec calendar_creates(struct(), String.t()) :: [struct()]
  def calendar_creates(user, meeting_id) do
    user
    |> EnqueuedJobs.for_user()
    |> Enum.filter(
      &(&1.worker == inspect(CalendarEventWorker) and &1.args["action"] == "create" and
          &1.args["meeting_id"] == meeting_id)
    )
  end

  @doc "The refund a refused seat's completion recorded (`:late_payment`)."
  @spec refunds_for(struct()) :: [struct()]
  def refunds_for(payment),
    do:
      payment.id |> RefundQueries.list_for_payment() |> Enum.filter(&(&1.source == :late_payment))
end
