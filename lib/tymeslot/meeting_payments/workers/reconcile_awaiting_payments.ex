defmodule Tymeslot.MeetingPayments.Workers.ReconcileAwaitingPayments do
  @moduledoc """
  Cron sweeper that reconciles `booking_payments` stuck in `pending` past a
  one-hour grace period. Acts as a safety net for missed Stripe webhooks:
  for every stale row that still has a `provider_checkout_id`, the
  worker settles it through `Tymeslot.MeetingPayments.CheckoutReconciliation`.

  A payment refunded or disputed before its completion was recorded is no
  longer `pending`, though its one-to-one booking or series still waits for
  that completion. It is settled the same way
  (`Tymeslot.MeetingPayments.EarlyReversalQueries`).

  It then releases the one-to-one bookings and series that have waited as long
  for a payment nobody can make, because their checkout never opened
  (`Tymeslot.MeetingPayments.UnopenedCheckouts`).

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
  alias Tymeslot.MeetingPayments.EarlyReversalQueries
  alias Tymeslot.MeetingPayments.UnopenedCheckouts

  # Longer than a checkout can be paid (30 minutes), so that nothing is
  # judged while its attendee may still be paying.
  @stale_after_seconds 60 * 60

  # How many payments reversed early one run settles; the rest wait for the next.
  @reversed_limit 200

  @type sweep_result :: %{
          reconciled: non_neg_integer(),
          released: non_neg_integer(),
          skipped: non_neg_integer(),
          errors: non_neg_integer()
        }

  @impl Oban.Worker
  def perform(_job) do
    cutoff =
      DateTime.utc_now()
      |> DateTime.add(-@stale_after_seconds, :second)
      |> DateTime.truncate(:second)

    unsettled =
      BookingPaymentQueries.list_stale_pending(cutoff) ++
        EarlyReversalQueries.list_held_before(cutoff, @reversed_limit)

    reconciled = Enum.map(unsettled, &CheckoutReconciliation.reconcile/1)

    outcomes = Enum.frequencies(reconciled ++ UnopenedCheckouts.release_held_before(cutoff))

    result = %{
      reconciled: Map.get(outcomes, :reconciled, 0),
      released: Map.get(outcomes, :released, 0),
      skipped: Map.get(outcomes, :skipped, 0),
      errors: Map.get(outcomes, :error, 0)
    }

    Logger.log(
      LogLevel.for_counts(Map.values(result)),
      "ReconcileAwaitingPayments sweep complete",
      reconciled: result.reconciled,
      released: result.released,
      skipped: result.skipped,
      errors: result.errors
    )

    {:ok, result}
  end
end
