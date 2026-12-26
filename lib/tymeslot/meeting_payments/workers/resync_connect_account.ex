defmodule Tymeslot.MeetingPayments.Workers.ResyncConnectAccount do
  @moduledoc """
  Pulls the latest state of a connected Stripe account and reconciles the
  local `connect_accounts` row.

  Scheduled in two cases:

    * the host returns to `/dashboard/payments` after connecting
      (`?return=1`, set by the OAuth callback; `?refresh=1` is only still
      accepted for old links, nothing produces it now), so the dashboard
      reflects the new capability flags without having to wait for the next
      `account.updated` webhook;
    * an `account.updated` webhook's place in the order of events is unknown,
      so only a fresh read tells the account's current state
      (`ConnectAccounts.apply_account_event/2`).

  Delegates the heavy lifting to `ConnectAccounts.apply_account_event/2`,
  which owns the ordering and the restriction-email side effect.
  """

  use Oban.Worker,
    queue: :payments,
    max_attempts: 5,
    unique: [
      keys: [:stripe_account_id],
      states: [:available, :scheduled, :executing, :retryable, :suspended],
      period: 60
    ]

  require Logger

  alias Tymeslot.Infrastructure.ExpectedJobOutcome
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Stripe.Error, as: StripeError
  alias Tymeslot.MeetingPayments.ConnectAccounts

  @behaviour ExpectedJobOutcome

  @doc """
  Schedules a resync of `stripe_account_id` in `delay_seconds`.

  With no delay, one scheduled in the last minute that has yet to finish
  stands in for it. With a delay the caller needs the account read after this
  moment, so only one that has yet to start does: a running one may be past
  its read already.
  """
  @spec schedule(String.t(), non_neg_integer()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def schedule(stripe_account_id, 0),
    do: %{stripe_account_id: stripe_account_id} |> new() |> Oban.insert()

  def schedule(stripe_account_id, delay_seconds)
      when is_integer(delay_seconds) and delay_seconds > 0 do
    %{stripe_account_id: stripe_account_id}
    |> new(
      schedule_in: delay_seconds,
      unique: [
        keys: [:stripe_account_id],
        states: [:available, :scheduled, :retryable, :suspended],
        period: 60
      ]
    )
    |> Oban.insert()
  end

  # A deleted or disconnected account is expected: Stripe answers
  # `resource_missing` for an account it does not know and `account_invalid`
  # for one that has revoked the platform's access, and the
  # `account.application.deauthorized` webhook settles its row. Any other
  # permanent refusal (an invalid key, say) stays recorded.
  @impl ExpectedJobOutcome
  def expected_outcome?(reason), do: account_gone?(reason)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"stripe_account_id" => stripe_account_id}})
      when is_binary(stripe_account_id) do
    case ConnectAccounts.resync(:stripe, stripe_account_id) do
      :ok ->
        :ok

      {:error, %StripeError{} = error} ->
        Logger.log(
          if(account_gone?(error), do: :info, else: :warning),
          "ResyncConnectAccount could not retrieve Stripe account",
          stripe_account_id: stripe_account_id,
          operation: error.operation,
          status: error.status,
          code: error.code,
          request_id: error.request_id
        )

        if StripeError.retryable?(error), do: {:error, error}, else: {:cancel, error}

      {:error, reason} ->
        Logger.warning("ResyncConnectAccount could not resync Stripe account",
          stripe_account_id: stripe_account_id,
          reason: LogFormat.reason(reason)
        )

        {:error, reason}
    end
  end

  def perform(%Oban.Job{args: args}) do
    Logger.error("ResyncConnectAccount missing stripe_account_id", args: LogFormat.reason(args))
    {:discard, "missing stripe_account_id"}
  end

  defp account_gone?(reason),
    do: StripeError.resource_missing?(reason) or StripeError.account_invalid?(reason)
end
