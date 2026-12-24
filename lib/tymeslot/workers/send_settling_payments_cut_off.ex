defmodule Tymeslot.Workers.SendSettlingPaymentsCutOff do
  @moduledoc """
  Tells a host that Tymeslot lost its access to their Stripe account while
  payments of cancelled bookings on it were still to be refunded
  (`Tymeslot.Emails.Templates.SettlingPaymentsCutOff`): the money was still
  on its way, or its refund had not been made. Only the host can refund them
  from here on, in their Stripe dashboard.

  Enqueued by `Tymeslot.MeetingPayments.ConnectAccountRetirement` when Stripe
  reports the access gone, with the payments of one host. They are loaded
  inside `perform/1`, and one that needs nothing any more, or whose host's
  account has been deleted, is left out. One job per set of payments, so a
  redelivered event sends nothing twice, and the send is claimed through
  `Tymeslot.Jobs.DeliveryClaims`, so neither does a rescued job.
  """

  use Oban.Worker,
    queue: :emails,
    max_attempts: 5,
    priority: 0,
    unique: [keys: [:booking_payment_ids], states: :all, period: :infinity]

  require Logger

  alias Tymeslot.Emails.Templates.SettlingPaymentsCutOff
  alias Tymeslot.Emails.Templates.SettlingPaymentsCutOff.CutOffContext
  alias Tymeslot.Infrastructure.ExpectedJobOutcome
  alias Tymeslot.Jobs.DeliveryClaims
  alias Tymeslot.MeetingPayments.BookingPayments
  alias Tymeslot.Notifications.Telemetry
  alias Tymeslot.Workers.TransactionalEmailDelivery

  @behaviour ExpectedJobOutcome

  @nothing_in_flight "no payment left in flight"

  @impl ExpectedJobOutcome
  def expected_outcome?(reason),
    do:
      reason == @nothing_in_flight or
        TransactionalEmailDelivery.recipient_rejected?(reason)

  @doc "The job telling one host of their payments `booking_payment_ids`."
  @spec new_for([Ecto.UUID.t(), ...]) :: Oban.Job.changeset()
  def new_for([_first | _rest] = booking_payment_ids),
    do: new(%{booking_payment_ids: Enum.sort(booking_payment_ids)})

  @impl Oban.Worker
  def perform(%Oban.Job{} = job),
    do: Telemetry.track_email_job(job, "send_settling_payments_cut_off", fn -> run(job) end)

  defp run(%Oban.Job{args: %{"booking_payment_ids" => ids}} = job) do
    case BookingPayments.list_payments_in_flight(ids) do
      [] ->
        {:cancel, @nothing_in_flight}

      [%{host_email: email} | _rest] when email in [nil, ""] ->
        Logger.warning("Settling payments email skipped, no host email",
          booking_payment_ids: ids
        )

        {:discard, "missing host_email"}

      payments ->
        DeliveryClaims.once(job, "settling_payments_cut_off_email", fn ->
          payments
          |> context()
          |> SettlingPaymentsCutOff.render()
          |> TransactionalEmailDelivery.deliver(job, "Settling payments email failed",
            booking_payment_ids: ids
          )
        end)
    end
  end

  defp context([first | _rest] = payments) do
    %CutOffContext{
      host_email: first.host_email,
      host_name: first.host_name,
      host_user_id: first.host_user_id,
      payments:
        Enum.map(
          payments,
          &Map.take(&1, [
            :amount_cents,
            :currency,
            :attendee_name,
            :attendee_email,
            :meeting_type_name
          ])
        )
    }
  end
end
