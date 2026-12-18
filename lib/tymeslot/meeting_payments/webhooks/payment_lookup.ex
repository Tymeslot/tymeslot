defmodule Tymeslot.MeetingPayments.Webhooks.PaymentLookup do
  @moduledoc """
  Resolves the `booking_payment` a provider's event refers to, and refuses to
  hand it over unless the event came from the account the booking was charged
  on, at the provider it was charged with.

  A provider may report on every account connected to the platform, including
  objects a host created on their own account outside Tymeslot. Every key the
  handlers resolve a row by (the checkout's reference, the payment's metadata)
  can be set by whoever creates the object, so a row is only returned when the
  event's `provider` and `account_id` equal the row's. Anything else is logged
  and answered with `nil`, which the handlers acknowledge so the provider
  stops retrying. A failure a later attempt can get past is not a `nil`: it is
  returned as `{:error, reason}`, which the handlers answer with
  `:retry_later`, so the event is redelivered rather than acknowledged
  unmatched.

  Checkout events resolve by:

    1. the checkout's id, once `CheckoutSessions` has attached it to the row.
       Only a checkout the platform opened can produce that value.
    2. the checkout's reference (the meeting id, `series:<series id>` for a
       paid series, or `seat_hold:<hold id>` for a held group seat), but only
       for a row with no checkout attached yet; a row whose stored checkout
       differs is someone else's.

  Refund and dispute events resolve by, cheapest first:

    1. the charge's id, present once `Webhooks.CheckoutCompleted` has
       backfilled it. The common case: real disputes and refunds arrive long
       after the booking is paid.
    2. the payment's id, written by the completed handler (an open checkout
       may name no payment yet), so it survives a failed charge-id backfill.
    3. the reference the payment itself carries, read back from the provider
       (`c:Tymeslot.MeetingPayments.Provider.fetch_booking_reference/2`), the
       last resort for an event that races ahead of the checkout's completion.
       It costs one API call and needs the account id from the event. A
       failure no retry can fix (an unknown payment, a refused or missing key)
       matches nothing, with an admin alert, since the event then goes
       unrecorded; any other failure of the call is the lookup's error.
  """

  require Logger

  alias Ecto.UUID
  alias Tymeslot.Infrastructure.AdminAlerts
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.Provider.Charge
  alias Tymeslot.MeetingPayments.Provider.Checkout
  alias Tymeslot.MeetingPayments.Provider.Dispute
  alias Tymeslot.MeetingPayments.Provider.Event
  alias Tymeslot.MeetingPayments.Provider.Refund
  alias Tymeslot.MeetingPayments.Providers
  alias Tymeslot.MeetingPayments.SeatPaymentQueries

  @doc """
  Resolves the row for a checkout event, or `nil`.
  """
  @spec find_for_checkout(Event.t(Checkout.t())) :: BookingPaymentSchema.t() | nil
  def find_for_checkout(%Event{object: %Checkout{} = checkout} = event) do
    checkout
    |> checkout_payment()
    |> owned_by_event_account(event)
  end

  @doc """
  Resolves the row for an event about a charge, or `nil`. `{:error, reason}`
  when the payment the last resort reads could not be read from the provider,
  for a reason a redelivery may get past.
  """
  @spec find_for_charge(Event.t(Charge.t() | Refund.t() | Dispute.t())) ::
          BookingPaymentSchema.t() | nil | {:error, term()}
  def find_for_charge(%Event{object: %{charge_id: charge_id, payment_id: payment_id}} = event) do
    case by_charge_id(charge_id) || by_payment_id(payment_id) ||
           by_payment_reference(event, payment_id, charge_id) do
      {:error, _reason} = error -> error
      payment -> owned_by_event_account(payment, event)
    end
  end

  defp owned_by_event_account(nil, _event), do: nil

  defp owned_by_event_account(
         %BookingPaymentSchema{provider: provider, stripe_account_id: account} = payment,
         %Event{provider: provider, account_id: account}
       )
       when is_binary(account),
       do: payment

  defp owned_by_event_account(%BookingPaymentSchema{} = payment, event) do
    Logger.warning("Connect webhook ignored: event account does not own the booking payment",
      event_id: event.id,
      event_type: Event.name(event),
      event_account: event.account_id,
      payment_id: payment.id,
      payment_account: payment.stripe_account_id
    )

    nil
  end

  defp checkout_payment(%Checkout{id: id} = checkout) when is_binary(id),
    do: BookingPaymentQueries.by_checkout_session(id) || unattached_by_reference(checkout)

  defp checkout_payment(checkout), do: unattached_by_reference(checkout)

  defp unattached_by_reference(%Checkout{reference: reference}) when is_binary(reference) do
    case by_reference(reference) do
      %BookingPaymentSchema{stripe_checkout_session_id: nil} = payment -> payment
      _attached_or_nil -> nil
    end
  end

  defp unattached_by_reference(_checkout), do: nil

  defp by_charge_id(charge_id) when is_binary(charge_id),
    do: BookingPaymentQueries.by_charge_id(charge_id)

  defp by_charge_id(_charge_id), do: nil

  defp by_payment_id(payment_id) when is_binary(payment_id),
    do: BookingPaymentQueries.by_payment_intent_id(payment_id)

  defp by_payment_id(_payment_id), do: nil

  defp by_payment_reference(%Event{account_id: account} = event, payment_id, charge_id)
       when is_binary(payment_id) and is_binary(account) do
    provider = Providers.module_for(event)

    case provider.fetch_booking_reference(payment_id, account) do
      {:ok, reference} ->
        by_reference(reference)

      {:error, reason} ->
        context = %{
          event_id: event.id,
          event_type: Event.name(event),
          charge_id: charge_id,
          payment_intent_id: payment_id,
          stripe_account_id: account
        }

        unreadable_payment(provider.error_kind(reason), reason, context)
    end
  end

  defp by_payment_reference(_event, _payment_id, _charge_id), do: nil

  defp unreadable_payment(:transient, reason, context) do
    Logger.warning(
      "payment lookup: could not retrieve payment intent for metadata match, retrying",
      Map.to_list(context) ++ [reason: LogFormat.reason(reason)]
    )

    {:error, reason}
  end

  # The event is acknowledged, as redelivering it would fail the same way for
  # as long as the provider keeps trying, so whatever refund or dispute it
  # carries is recorded only by hand.
  defp unreadable_payment(_refused_or_other, reason, context) do
    Logger.error(
      "payment lookup: payment intent unreadable for good, event acknowledged unmatched",
      Map.to_list(context) ++ [reason: LogFormat.reason(reason)]
    )

    AdminAlerts.report(:connect_event_unmatched,
      summary: "A Connect charge event could not be matched to a booking payment",
      reason: reason,
      context: context
    )

    nil
  end

  # A reference names the meeting a payment is for, or, prefixed, the series
  # or the seat hold. Strict on the owner: a meeting's own payment only,
  # never its series' or a seat's.
  defp by_reference("series:" <> series_id), do: BookingPaymentQueries.by_series_id(series_id)

  defp by_reference("seat_hold:" <> hold_id),
    do: SeatPaymentQueries.by_seat_hold_id(hold_id)

  defp by_reference(meeting_id) when is_binary(meeting_id) do
    case UUID.cast(meeting_id) do
      {:ok, uuid} -> BookingPaymentQueries.by_meeting_id(uuid)
      :error -> nil
    end
  end

  defp by_reference(nil), do: nil
end
