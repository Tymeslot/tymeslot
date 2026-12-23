defmodule Tymeslot.MeetingPayments.Workers.DeauthorizeConnectAccount do
  @moduledoc """
  Revokes the platform's access to a Stripe account Tymeslot no longer holds:
  one it refused, or one the host disconnected (or whose owner was deleted),
  which is scheduled after a delay so a checkout session still open can be
  refunded first. Accounts created by the platform before OAuth are revoked
  too; should Stripe refuse one as platform-controlled, the job is cancelled
  with a warning, since no retry can change that.

  An account that has a live row by the time this runs has been connected
  again, by the same host or another, and is left alone.

  An account with a payment to be refunded on arrival
  (`SettlingPaymentQueries`), or with a refund of one still pending, is not
  revoked yet, since the refund needs the access. The job snoozes, looking
  again every hour, and asks Stripe about each such payment itself in case
  its event was lost. The wait ends two weeks after the last of them was
  marked, by when a bank debit has long settled: the account is revoked all
  the same, and an admin alert names the payments nobody can refund from
  Tymeslot any more. Snoozing does not count as an attempt. Stripe reporting
  the access gone ends the wait early (`cancel_waiting/1`): the host is told
  then which payments are theirs to refund
  (`ConnectAccountRetirement.handle_deauthorized/3`).

  A failed attempt is retried with Oban's default backoff, which over twenty
  attempts spans days. When the last one fails, an admin alert names the
  account, since Tymeslot would otherwise keep access to an account it has no
  row for with nobody told.

  Revoking needs `STRIPE_CONNECT_CLIENT_ID`. Without it nothing is sent to
  Stripe and the attempt fails, retried and finally alerted like any other
  failure, so an operator who sets the variable within the retry window still
  gets the access revoked.
  """

  use Oban.Worker,
    queue: :payments,
    max_attempts: 20,
    unique: [
      keys: [:stripe_account_id],
      states: [:available, :scheduled, :executing, :retryable, :suspended],
      period: 60
    ]

  require Logger

  alias Tymeslot.Infrastructure.AdminAlerts
  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Stripe.ConnectOAuth, as: StripeOAuthClient
  alias Tymeslot.Jobs
  alias Tymeslot.MeetingPayments.CheckoutReconciliation
  alias Tymeslot.MeetingPayments.ConnectAccountQueries
  alias Tymeslot.MeetingPayments.ConnectAccountSchema
  alias Tymeslot.MeetingPayments.Providers.Stripe.OAuth
  alias Tymeslot.MeetingPayments.SettlingPaymentQueries

  @settling_snooze_seconds 60 * 60
  @settling_wait_days 14

  @doc """
  Schedules the revocation of `stripe_account_id` to run in `delay_seconds`.

  There is one pending job per account: scheduling again while one waits,
  scheduled or retrying, moves its time, so the latest caller decides when the
  revocation is due (`0` for now). A job already due (`available`) keeps its
  time, as Oban cannot move it back to scheduled. A job already running or
  completed does not count, and a new one is inserted.
  """
  @spec schedule(String.t(), non_neg_integer()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def schedule(stripe_account_id, delay_seconds) when is_binary(stripe_account_id) do
    %{stripe_account_id: stripe_account_id}
    |> new(
      schedule_in: delay_seconds,
      unique: [
        period: :infinity,
        keys: [:stripe_account_id],
        states: [:available, :scheduled, :retryable]
      ],
      replace: [scheduled: [:scheduled_at], retryable: [:scheduled_at]]
    )
    |> Oban.insert()
  end

  @doc """
  Drops the pending revocation of `stripe_account_id`, if any, once the
  account's owner has ended the access at Stripe: nothing is left to revoke,
  and no payment can be refunded by waiting. A job already running is left
  alone.
  """
  @spec cancel_waiting(String.t()) :: :ok
  def cancel_waiting(stripe_account_id) when is_binary(stripe_account_id) do
    {_deleted, _rows} = Jobs.delete_connect_account_jobs(__MODULE__, stripe_account_id)
    :ok
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"stripe_account_id" => stripe_account_id}} = job)
      when is_binary(stripe_account_id) do
    if connected?(stripe_account_id),
      do: :ok,
      else: revoke_once_settled(job, stripe_account_id)
  end

  def perform(%Oban.Job{args: args}) do
    Logger.error("DeauthorizeConnectAccount missing stripe_account_id",
      args: LogFormat.reason(args)
    )

    {:discard, "missing stripe_account_id"}
  end

  defp connected?(stripe_account_id) do
    match?(
      %ConnectAccountSchema{},
      ConnectAccountQueries.by_provider_account(:stripe, stripe_account_id)
    )
  end

  defp revoke_once_settled(job, stripe_account_id) do
    payments = awaited(stripe_account_id)

    cond do
      Enum.any?(payments, &worth_waiting_for?/1) ->
        {:snooze, @settling_snooze_seconds}

      # Asked again right before revoking: `awaited/1` makes requests to
      # Stripe, long enough for a host to connect the account meanwhile.
      connected?(stripe_account_id) ->
        :ok

      true ->
        with :ok <- revoke(job, stripe_account_id),
             do: alert_cut_off(stripe_account_id, payments)
    end
  end

  # Read again after asking Stripe, which can settle a payment or record
  # its refund.
  defp awaited(stripe_account_id) do
    case SettlingPaymentQueries.list_awaited(:stripe, stripe_account_id) do
      [] ->
        []

      payments ->
        payments |> Enum.filter(&is_nil(&1.paid_at)) |> Enum.each(&reconcile/1)
        SettlingPaymentQueries.list_awaited(:stripe, stripe_account_id)
    end
  end

  # A crash over one payment must not use up the attempts of the revocation.
  defp reconcile(payment) do
    CheckoutReconciliation.reconcile(payment)
  rescue
    exception ->
      ErrorTracking.report_error(exception, __STACKTRACE__, %{booking_payment_id: payment.id})
  end

  defp worth_waiting_for?(payment) do
    give_up_at = DateTime.add(payment.refund_on_arrival_since, @settling_wait_days, :day)
    DateTime.before?(DateTime.utc_now(), give_up_at)
  end

  defp alert_cut_off(_stripe_account_id, []), do: :ok

  defp alert_cut_off(stripe_account_id, payments) do
    AdminAlerts.report(:connect_revoked_while_settling,
      summary: "Access to a Stripe account ended with payments on it still to be refunded",
      context: %{
        stripe_account_id: stripe_account_id,
        booking_payment_ids: Enum.map(payments, & &1.id)
      }
    )

    :ok
  end

  defp revoke(job, stripe_account_id) do
    if OAuth.configured?(),
      do: request_revocation(job, stripe_account_id),
      else: fail(job, stripe_account_id, :oauth_not_configured)
  end

  defp request_revocation(job, stripe_account_id) do
    case StripeOAuthClient.deauthorize(stripe_account_id) do
      :ok ->
        :ok

      {:error, :not_connected} ->
        :ok

      {:error, :controlled_account} ->
        Logger.warning("Stripe refused to revoke a platform-controlled account",
          stripe_account_id: stripe_account_id
        )

        {:cancel, :controlled_account}

      {:error, :oauth_failed} ->
        fail(job, stripe_account_id, :oauth_failed)
    end
  end

  defp fail(job, stripe_account_id, reason) do
    if job.attempt >= job.max_attempts, do: alert(job, stripe_account_id, reason)
    {:error, reason}
  end

  # The reason is this module's or `StripeOAuthClient`'s own atom, never anything read
  # from Stripe's response, so no detail of it reaches the alert.
  defp alert(job, stripe_account_id, reason) do
    Logger.error("Revoking a Stripe connection failed for good",
      stripe_account_id: stripe_account_id,
      reason: LogFormat.reason(reason)
    )

    AdminAlerts.report(:connect_revocation_failed,
      summary: "Tymeslot's access to a Stripe account could not be revoked",
      reason: reason,
      context: %{stripe_account_id: stripe_account_id, oban_job_id: job.id}
    )
  end
end
