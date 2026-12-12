defmodule Tymeslot.MeetingPayments.CheckoutReconciliation do
  @moduledoc """
  Settles a pending payment whose Checkout outcome never arrived by webhook.

  The payment's Checkout session is read from Stripe and, once it is paid or
  expired, the matching webhook handler is replayed with a synthetic event,
  so the calendar push, the emails and the meeting's status all go through
  the one code path a delivered webhook takes. Used by the stale-payment
  sweep (`Tymeslot.MeetingPayments.Workers.ReconcileAwaitingPayments`) and
  the seat-hold sweep (`Tymeslot.Meetings.Workers.ExpireSeatHolds`).
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Stripe.CheckoutSessions, as: StripeCheckoutSessions
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.Webhooks.CheckoutSessionCompleted
  alias Tymeslot.MeetingPayments.Webhooks.CheckoutSessionExpired

  @doc """
  Reconciles one pending payment with its Checkout session: replays
  completion for a paid session, or expiry for an expired one. A session
  still open is `:skipped`, for a later run; one Stripe would not return is
  `:error`.

  A handler that fails is logged and still counts as `:reconciled`: the
  session was settled at Stripe, and the handler's own failure is what
  needs looking at, not another poll.
  """
  @spec reconcile(BookingPaymentSchema.t()) :: :reconciled | :skipped | :error
  def reconcile(%BookingPaymentSchema{stripe_checkout_session_id: session_id} = payment)
      when is_binary(session_id) do
    case StripeCheckoutSessions.retrieve(session_id,
           connect_account: payment.stripe_account_id
         ) do
      {:ok, session} -> dispatch(payment, session)
      {:error, reason} -> log_error(payment, reason)
    end
  end

  defp dispatch(payment, %{"payment_status" => "paid"} = session) do
    handle_or_log(payment, &CheckoutSessionCompleted.handle/1, synthetic_event(payment, session))
    :reconciled
  end

  defp dispatch(payment, %{"status" => "expired"} = session) do
    handle_or_log(payment, &CheckoutSessionExpired.handle/1, synthetic_event(payment, session))
    :reconciled
  end

  defp dispatch(_payment, _session), do: :skipped

  # The log text names the sweep that has always written it, so existing
  # searches and alerts on it keep matching.
  defp handle_or_log(payment, handler, event) do
    case handler.(event) do
      :ok ->
        :ok

      {:ok, _result} ->
        :ok

      {:error, _kind, reason} ->
        Logger.error("ReconcileAwaitingPayments handler failed",
          booking_payment_id: payment.id,
          reason: LogFormat.reason(reason)
        )

        :ok
    end
  end

  # The session was retrieved from the row's own connected account, so the
  # event carries that account exactly as Stripe's delivery would; the
  # handlers refuse any event whose account does not own the row.
  defp synthetic_event(payment, session) do
    %{
      "id" => "reconcile:#{payment.stripe_checkout_session_id}",
      "account" => payment.stripe_account_id,
      "data" => %{"object" => session}
    }
  end

  defp log_error(payment, reason) do
    Logger.warning("ReconcileAwaitingPayments could not retrieve Stripe session",
      booking_payment_id: payment.id,
      stripe_checkout_session_id: payment.stripe_checkout_session_id,
      reason: LogFormat.reason(reason)
    )

    :error
  end
end
