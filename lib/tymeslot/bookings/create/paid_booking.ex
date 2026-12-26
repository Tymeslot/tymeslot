defmodule Tymeslot.Bookings.Create.PaidBooking do
  @moduledoc """
  Creating a booking that has to be paid for before it counts.

  A free booking is one transaction: insert the meeting, its guests and its
  calendar job, and roll all three back together if any fails. A paid booking
  cannot be, because it has to talk to Stripe, and that is why it lives apart
  from the free path rather than as a branch inside it.

  ## Why the checkout call is outside the transaction

  Holding a pooled database connection open across a network round-trip to
  Stripe risks exhausting the pool whenever Stripe is slow. So the meeting is
  created and conflict-checked atomically first, and the Stripe call follows
  once the connection is back in the pool.

  ## What replaces the rollback

  Without a transaction spanning both, a failure after the meeting exists has
  to be compensated by hand: the meeting is expired so its slot is released
  immediately instead of sitting as `awaiting_payment` until a sweep notices.
  That applies to a failed checkout *and* to failed guest insertion, which
  runs after the meeting is committed.

  The sweep of unpaid bookings
  (`Tymeslot.MeetingPayments.Workers.ReconcileAwaitingPayments`) is the net
  for failures that cannot be observed from here at all: a stop before the
  checkout opened, or between that and the client reaching the redirect.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.MeetingPayments.Checkout
  alias Tymeslot.Meetings.Scheduling

  @typedoc "The successful outcome: a held slot plus somewhere to go and pay."
  @type result ::
          {:ok, :payment_required,
           %{
             required(:meeting) => map(),
             required(:checkout_url) => String.t(),
             optional(:seat_hold) => map()
           }}
          | {:error, term()}

  @doc """
  Creates the meeting in `awaiting_payment`, adds its guests, and opens a
  Stripe checkout session.

  Takes the callbacks the caller already owns rather than reaching back into
  `Create`: `create_meeting` applies the conflict check, `create_guests`
  applies the guest policy, and `classify_error` maps a raw failure onto the
  caller's semantic error vocabulary.

  The booking is not counted as created here: its payment counts it
  (`Tymeslot.MeetingPayments.Webhooks.CheckoutCompleted`).
  """
  @spec create(map(), map(), keyword()) :: result()
  def create(meeting_attrs, booking_data, callbacks) do
    create_meeting = Keyword.fetch!(callbacks, :create_meeting)
    create_guests = Keyword.fetch!(callbacks, :create_guests)
    classify_error = Keyword.fetch!(callbacks, :classify_error)

    paid_attrs = Map.put(meeting_attrs, :status, :awaiting_payment)

    with {:ok, meeting} <- create_meeting.(paid_attrs),
         {:ok, _guests} <- guests_or_expire(meeting, booking_data, create_guests),
         {:ok, %{checkout_url: url}} <- checkout_or_expire(meeting, booking_data) do
      {:ok, :payment_required, %{meeting: meeting, checkout_url: url}}
    else
      {:error, reason} -> {:error, classify_error.(reason)}
    end
  end

  defp guests_or_expire(meeting, booking_data, create_guests) do
    case create_guests.(meeting, booking_data) do
      {:ok, guests} ->
        {:ok, guests}

      {:error, reason} ->
        expire_unpaid_meeting(meeting, reason)
        {:error, reason}
    end
  end

  # A booking made inside an embed returns from Stripe marked as such
  # (`Checkout.create_checkout_session/2`).
  defp checkout_or_expire(meeting, booking_data) do
    opts = [embedded: Map.get(booking_data, :checkout_from_embed) == true]

    case Checkout.create_checkout_session(meeting, opts) do
      {:ok, result} ->
        {:ok, result}

      {:error, reason} ->
        expire_unpaid_meeting(meeting, reason)
        {:error, {:checkout_failed, reason}}
    end
  end

  # Best-effort: the booking has already failed, and failing to expire it only
  # means the sweep of unpaid bookings frees the slot in about an hour instead
  # of now.
  defp expire_unpaid_meeting(meeting, reason) do
    case Scheduling.update_meeting_with_conflict_check(meeting, %{status: :expired}) do
      {:ok, _expired} ->
        :ok

      {:error, expire_error} ->
        Logger.warning("Failed to expire meeting after checkout failure",
          meeting_id: meeting.id,
          checkout_error: LogFormat.reason(reason),
          expire_error: LogFormat.reason(expire_error)
        )

        :ok
    end
  end
end
