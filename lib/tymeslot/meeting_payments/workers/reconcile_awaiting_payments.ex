defmodule Tymeslot.MeetingPayments.Workers.ReconcileAwaitingPayments do
  @moduledoc """
  Cron sweeper that reconciles `booking_payments` stuck in `pending` past a
  one-hour grace period. Acts as a safety net for missed Stripe webhooks:
  for every stale row that still has a `provider_checkout_id`, the
  worker settles it through `Tymeslot.MeetingPayments.CheckoutReconciliation`.

  Runs every 15 minutes (configured in the Oban crontab). Failures for a
  single row are logged and counted but never stop the sweep — one host
  with a broken connected account must not block reconciliation for
  everyone else.
  """

  use Oban.Worker,
    queue: :payments,
    max_attempts: 1,
    unique: [period: 60]

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogLevel
  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.CheckoutReconciliation

  @stale_after_seconds 60 * 60

  @type sweep_result :: %{
          reconciled: non_neg_integer(),
          skipped: non_neg_integer(),
          errors: non_neg_integer()
        }

  @impl Oban.Worker
  def perform(_job) do
    cutoff =
      DateTime.utc_now()
      |> DateTime.add(-@stale_after_seconds, :second)
      |> DateTime.truncate(:second)

    payments = BookingPaymentQueries.list_stale_pending(cutoff)

    result =
      Enum.reduce(payments, %{reconciled: 0, skipped: 0, errors: 0}, fn payment, acc ->
        case CheckoutReconciliation.reconcile(payment) do
          :reconciled -> Map.update!(acc, :reconciled, &(&1 + 1))
          :skipped -> Map.update!(acc, :skipped, &(&1 + 1))
          :error -> Map.update!(acc, :errors, &(&1 + 1))
        end
      end)

    Logger.log(
      LogLevel.for_counts(Map.values(result)),
      "ReconcileAwaitingPayments sweep complete",
      reconciled: result.reconciled,
      skipped: result.skipped,
      errors: result.errors
    )

    {:ok, result}
  end
end
