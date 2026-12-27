defmodule Tymeslot.MeetingPayments.CheckoutOutcome do
  @moduledoc """
  What an attendee returning from checkout should be told about their
  booking, derived from the payment and meeting rows alone.

  The rule lives here so the return page renders an answer instead of deriving
  one. A paid booking is not confirmed merely because it was not declined,
  expired or held: the attendee may have withdrawn it or the host cancelled it,
  and a failed payment is reported as failed rather than left pending.

  Two facts carry the classification, and neither is `payment.status`:

    * `payment.paid_at` proves this checkout's payment cycle completed. The
      status cannot, because refunding a released request flips it to
      `:refunded` while the booking's story is still "paid, then declined".
    * The meeting's own status and gate fields say what became of the booking
      once paid. `Approval.declined?/1` is the only proof of a decline:
      `approval_resolved_at` is stamped by an approval as well.

  A payment can complete and still book nothing: the booking had started,
  its slot had gone, its host was leaving, or it had been cancelled while the
  checkout was open. The webhook then refunds all of it, and the outcome is
  `:too_late`, whichever of these it was.

  A held group seat is classified by its hold instead (`classify_seat/2`):
  the group meeting is shared, so its status says how the session stands,
  not whether this booker's seats were paid.
  """

  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.Meetings.Approval
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Meetings.SeatHoldSchema

  @type t ::
          :processing
          | :failed
          | :awaiting_approval
          | :declined
          | :expired
          | :too_late
          | :confirmed
          | :cancelled

  @typedoc """
  The outcomes a held seat's checkout can have: a seat never waits for the
  host's approval, so never `:awaiting_approval` or `:declined`; and only a
  seat's checkout can be overtaken by its session moving (`:moved`).
  """
  @type seat ::
          :processing | :failed | :expired | :too_late | :confirmed | :cancelled | :moved

  # A booking in one of these is on, whatever else happened to it since.
  @live_statuses [:confirmed, :completed, :reschedule_requested]

  # The booking has not caught up with a payment that cleared yet. The webhook
  # writes both rows in one transaction, so this is a moment, not a state.
  @pre_payment_statuses [:pending, :awaiting_payment]

  @doc """
  Classifies a checkout for the attendee. `nil` for either row means there is
  nothing to judge yet, which reads as `:processing`.
  """
  @spec classify(BookingPaymentSchema.t() | nil, MeetingSchema.t() | nil) :: t()
  def classify(nil, _meeting), do: :processing
  def classify(_payment, nil), do: :processing

  def classify(%{paid_at: nil, status: :failed}, _meeting), do: :failed
  # An unpaid checkout whose booking was released will never complete.
  def classify(%{paid_at: nil}, %{status: status}) do
    if MeetingState.released_status?(status), do: :failed, else: :processing
  end

  def classify(_paid, %{status: :expired, approval_resolved_at: %DateTime{}}), do: :expired

  def classify(paid, meeting) do
    cond do
      Approval.declined?(meeting) -> :declined
      MeetingState.awaiting_approval?(meeting) -> :awaiting_approval
      paid_too_late?(paid, meeting) -> :too_late
      true -> booking_outcome(meeting.status)
    end
  end

  @doc """
  Classifies a held group seat's checkout for its booker, from the hold and
  the payment opened for it, in the vocabulary `classify/2` uses, plus
  `:moved`:

    * `:processing` while the hold is held with its payment still pending,
      and when there is no hold to judge;
    * `:confirmed` once the hold became a seat, even one cancelled since;
    * `:cancelled` when the hold was released, unpaid, because its session
      was cancelled;
    * `:moved` when the hold was released because its host moved the
      planned session to another time, paid or not: a payment that
      completed after the move is refunded;
    * `:failed` when the payment failed, unpaid;
    * `:too_late` for any other release of a paid hold: the payment could
      not book the seats (the session had started or been cancelled, or the
      hold had lapsed and the session was full, say) and is refunded;
    * `:expired` for any other release: the checkout lapsed or was left.
  """
  @spec classify_seat(SeatHoldSchema.t() | nil, BookingPaymentSchema.t() | nil) :: seat()
  def classify_seat(nil, _payment), do: :processing
  def classify_seat(%SeatHoldSchema{status: :converted}, _payment), do: :confirmed

  def classify_seat(
        %SeatHoldSchema{status: :released, released_reason: :session_moved},
        _payment
      ),
      do: :moved

  # A payment that books its seats converts the hold, so one completed beside
  # a released hold was refused, whether the hold had lapsed before it or was
  # released by the refusal itself.
  def classify_seat(%SeatHoldSchema{status: :released}, %{paid_at: %DateTime{}}), do: :too_late

  def classify_seat(
        %SeatHoldSchema{status: :released, released_reason: :meeting_cancelled},
        _payment
      ),
      do: :cancelled

  def classify_seat(%SeatHoldSchema{status: :released, released_reason: :failed}, _payment),
    do: :failed

  def classify_seat(%SeatHoldSchema{status: :released}, _payment), do: :expired
  def classify_seat(%SeatHoldSchema{status: :held}, %{status: :failed}), do: :failed
  def classify_seat(%SeatHoldSchema{status: :held}, _payment), do: :processing

  # A refused booking is left expired, or cancelled if it was before the
  # payment came. A confirmed booking whose reschedule request lapsed is
  # expired too, but went ahead first and is refunded nothing by itself.
  defp paid_too_late?(_paid, %{status: :expired} = meeting),
    do: not MeetingState.reschedule_request_lapsed?(meeting)

  # Both times are stored to the second, so a payment that came just after the
  # cancellation can carry the same one.
  defp paid_too_late?(%{paid_at: paid_at}, %{status: :cancelled, cancelled_at: %DateTime{} = at}),
    do: not DateTime.before?(paid_at, at)

  defp paid_too_late?(_paid, _meeting), do: false

  defp booking_outcome(status) when status in @live_statuses, do: :confirmed
  defp booking_outcome(status) when status in @pre_payment_statuses, do: :processing
  defp booking_outcome(_released), do: :cancelled
end
