defmodule TymeslotWeb.Components.Dashboard.Meetings.ParticipantPaymentPill do
  @moduledoc """
  The pill beside a participant of a paid group session saying what their
  seat's payment stands at: what they paid (and for how many seats, when
  more than one), refunded in full or in part, or disputed. A package is paid
  once for all its dates, so on each of them the pill says so.

  Renders nothing for a free seat, for a payment in any other state (a
  checkout never completed has no participant to show it on), or when the
  payment was not loaded.
  """

  use Phoenix.Component
  use Gettext, backend: TymeslotWeb.Gettext

  alias Ecto.Association.NotLoaded
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias TymeslotWeb.Components.CoreComponents.Feedback

  import TymeslotWeb.Components.PaymentHelpers, only: [format_amount: 2]

  attr :payment, :any,
    required: true,
    doc: "the participant's `booking_payment`: a payment, nil, or not loaded"

  attr :package, :boolean,
    default: false,
    doc: "whether the seat is on a date of a package, whose payment is for every date"

  @spec participant_payment_pill(map()) :: Phoenix.LiveView.Rendered.t()
  def participant_payment_pill(assigns) do
    assigns = assign(assigns, :presentation, presentation(assigns.payment, assigns.package))

    ~H"""
    <Feedback.pill
      :if={@presentation}
      tone={elem(@presentation, 0)}
      class="flex-none"
      data-testid="participant-payment"
    >
      {elem(@presentation, 1)}
    </Feedback.pill>
    """
  end

  defp presentation(%BookingPaymentSchema{status: :paid} = payment, package?),
    do: {:success, paid_label(payment, package?)}

  # The bare statuses read as the payments table words them, from its domain.
  defp presentation(%BookingPaymentSchema{status: :refunded}, _package?),
    do: {:neutral, dgettext("dashboard_payments", "Refunded")}

  # Some money is back with the participant and some still with the host, so
  # it reads apart from a seat refunded in full.
  defp presentation(%BookingPaymentSchema{status: :partially_refunded} = payment, _package?),
    do:
      {:warning,
       dgettext("dashboard_bookings", "%{amount} refunded",
         amount: format_amount(payment.refunded_amount_cents, payment.currency)
       )}

  defp presentation(%BookingPaymentSchema{status: :disputed}, _package?),
    do: {:danger, dgettext("dashboard_payments", "Disputed")}

  # The card query preloads every participant's payment; one that is not
  # loaded is a caller that skipped it, and a pill left out beats a crashed
  # meetings list.
  defp presentation(%NotLoaded{}, _package?), do: nil

  defp presentation(_free_or_unsettled, _package?), do: nil

  # One whole phrase per shape, so a translation never stitches a count onto
  # an amount. A package takes no guests, so its payment is for one seat.
  defp paid_label(payment, true),
    do:
      dgettext("dashboard_bookings", "%{amount} paid for the package",
        amount: format_amount(payment.amount_cents, payment.currency)
      )

  defp paid_label(%{seats: seats} = payment, _package?) when is_integer(seats) and seats > 1,
    do:
      dngettext(
        "dashboard_bookings",
        "%{amount} paid · %{count} seat",
        "%{amount} paid · %{count} seats",
        seats,
        amount: format_amount(payment.amount_cents, payment.currency)
      )

  defp paid_label(payment, _package?),
    do:
      dgettext("dashboard_bookings", "%{amount} paid",
        amount: format_amount(payment.amount_cents, payment.currency)
      )
end
