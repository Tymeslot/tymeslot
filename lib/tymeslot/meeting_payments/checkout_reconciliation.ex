defmodule Tymeslot.MeetingPayments.CheckoutReconciliation do
  @moduledoc """
  Settles an unpaid payment whose Checkout outcome never arrived by webhook.

  The payment's checkout is read from its provider and, once it is paid or
  expired, handed to the matching webhook handler as an event of its own,
  so the calendar push, the emails and the meeting's status all go through
  the one code path a delivered webhook takes. Used by the stale-payment
  sweep (`Tymeslot.MeetingPayments.Workers.ReconcileAwaitingPayments`), the
  seat-hold sweep (`Tymeslot.Meetings.Workers.ExpireSeatHolds`) and a
  revocation waiting for a payment to settle
  (`Tymeslot.MeetingPayments.Workers.DeauthorizeConnectAccount`).
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.Provider.Checkout
  alias Tymeslot.MeetingPayments.Provider.Event
  alias Tymeslot.MeetingPayments.Providers
  alias Tymeslot.MeetingPayments.SettlingPaymentQueries
  alias Tymeslot.MeetingPayments.Webhooks.CheckoutCompleted
  alias Tymeslot.MeetingPayments.Webhooks.FailAndExpire

  @doc """
  Reconciles one unpaid payment with its checkout: replays completion for a
  paid one, or expiry for an expired one. A checkout still open, or whose
  money is still to arrive (noted on the payment,
  `SettlingPaymentQueries.record_settling/2`), is `:skipped`, for a later
  run; one the provider would not return is `:error`.

  A handler that fails is logged and still counts as `:reconciled`: the
  checkout was settled at the provider, and the handler's own failure is what
  needs looking at, not another poll.
  """
  @spec reconcile(BookingPaymentSchema.t()) :: :reconciled | :skipped | :error
  def reconcile(%BookingPaymentSchema{provider_checkout_id: checkout_id} = payment)
      when is_binary(checkout_id) do
    provider = Providers.module_for(payment)

    case provider.fetch_checkout(checkout_id, payment.provider_account_id) do
      {:ok, checkout} -> dispatch(payment, checkout, provider)
      {:error, reason} -> log_error(payment, reason)
    end
  end

  defp dispatch(payment, %Checkout{state: :paid} = checkout, provider) do
    event = event(payment, checkout, provider.checkout_event_type(:paid))
    log_failure(payment, CheckoutCompleted.handle(event))
    :reconciled
  end

  defp dispatch(payment, %Checkout{state: :expired} = checkout, provider) do
    event = event(payment, checkout, provider.checkout_event_type(:expired))
    log_failure(payment, FailAndExpire.handle(event, :webhook_expired))
    :reconciled
  end

  defp dispatch(payment, %Checkout{state: :processing}, _provider) do
    SettlingPaymentQueries.record_settling(payment, DateTime.utc_now(:second))
    :skipped
  end

  defp dispatch(_payment, _open, _provider), do: :skipped

  # The log text names the sweep that has always written it, so existing
  # searches and alerts on it keep matching.
  defp log_failure(payment, {:error, _kind, reason}) do
    Logger.error("ReconcileAwaitingPayments handler failed",
      booking_payment_id: payment.id,
      reason: LogFormat.reason(reason)
    )
  end

  defp log_failure(_payment, _handled), do: :ok

  # The checkout was read from the row's own account, so the event carries
  # that account exactly as the provider's delivery would; the handlers
  # refuse any event whose account does not own the row.
  defp event(payment, checkout, type) do
    %Event{
      provider: payment.provider,
      id: "reconcile:#{payment.provider_checkout_id}",
      type: type,
      account_id: payment.provider_account_id,
      object: checkout
    }
  end

  defp log_error(payment, reason) do
    Logger.warning("ReconcileAwaitingPayments could not retrieve Stripe session",
      booking_payment_id: payment.id,
      stripe_checkout_session_id: payment.provider_checkout_id,
      reason: LogFormat.reason(reason)
    )

    :error
  end
end
