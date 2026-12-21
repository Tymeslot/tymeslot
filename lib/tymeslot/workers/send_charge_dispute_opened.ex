defmodule Tymeslot.Workers.SendChargeDisputeOpened do
  @moduledoc """
  Sends the host email notifying them that Stripe has opened a dispute on a
  charge linked to one of their booking payments.

  Enqueued from the `charge.dispute.created` webhook handler after the
  `booking_payment` row has been transitioned to `disputed`. Loads a fresh
  booking-payment row inside `perform/1` to avoid acting on stale data.

  The send is claimed through `Tymeslot.Jobs.DeliveryClaims`, so a job the
  Oban lifeline rescues after the email went out does not send it again.
  """

  use Oban.Worker,
    queue: :emails,
    max_attempts: 5,
    priority: 0,
    unique: [
      keys: [:booking_payment_id],
      states: [:available, :scheduled, :executing, :retryable, :suspended],
      period: 86_400
    ]

  require Logger

  alias Tymeslot.Emails.Templates.ChargeDisputeOpened
  alias Tymeslot.Emails.Templates.ChargeDisputeOpened.DisputeContext
  alias Tymeslot.Infrastructure.ExpectedJobOutcome
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Jobs.DeliveryClaims
  alias Tymeslot.MeetingPayments.BookingPayments
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.Notifications.Telemetry
  alias Tymeslot.Workers.TransactionalEmailDelivery

  @behaviour ExpectedJobOutcome

  # The payment is gone, or the recipient already raised its own alert;
  # missing ids and a payment without a host email are recorded.
  @payment_gone "booking_payment not found"

  @impl ExpectedJobOutcome
  def expected_outcome?(reason),
    do: reason in [@payment_gone] or TransactionalEmailDelivery.recipient_rejected?(reason)

  @impl Oban.Worker
  def perform(%Oban.Job{} = job),
    do: Telemetry.track_email_job(job, "send_charge_dispute_opened", fn -> run(job) end)

  defp run(%Oban.Job{args: %{"booking_payment_id" => booking_payment_id} = args} = job) do
    case BookingPayments.get_payment(booking_payment_id) do
      nil ->
        Logger.warning("Dispute email skipped — booking_payment not found",
          booking_payment_id: booking_payment_id
        )

        {:discard, @payment_gone}

      %BookingPaymentSchema{host_email: host_email}
      when host_email in [nil, ""] ->
        Logger.warning("Dispute email skipped — booking_payment has no host_email",
          booking_payment_id: booking_payment_id
        )

        {:discard, "missing host_email"}

      %BookingPaymentSchema{} = payment ->
        DeliveryClaims.once(job, "dispute_email", fn -> send_email(payment, args, job) end)
    end
  end

  defp run(%Oban.Job{args: args}) do
    Logger.error("SendChargeDisputeOpened missing booking_payment_id",
      args: LogFormat.reason(args)
    )

    {:discard, "missing booking_payment_id"}
  end

  defp send_email(payment, args, job) do
    context = build_context(payment, args)

    context
    |> ChargeDisputeOpened.render()
    |> TransactionalEmailDelivery.deliver(job, "Dispute email delivery failed",
      booking_payment_id: payment.id
    )
  end

  defp build_context(%BookingPaymentSchema{} = payment, args) do
    # A series payment is named after its first session.
    meeting = payment |> BookingPayments.meetings_for_payment() |> List.first()

    %DisputeContext{
      host_email: payment.host_email,
      host_name: payment.host_name,
      host_user_id: payment.host_user_id,
      amount_cents: payment.amount_cents,
      currency: payment.currency,
      attendee_email: payment.attendee_email,
      attendee_name: payment.attendee_name,
      meeting_title: meeting_title(meeting, payment),
      stripe_charge_id: payment.provider_charge_id,
      reason: Map.get(args, "reason")
    }
  end

  defp meeting_title(%{title: title}, _payment) when is_binary(title) and title != "", do: title
  defp meeting_title(_meeting, %{meeting_type_name: name}) when is_binary(name), do: name
  defp meeting_title(_meeting, _payment), do: nil
end
