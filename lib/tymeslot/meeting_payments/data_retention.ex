defmodule Tymeslot.MeetingPayments.DataRetention do
  @moduledoc """
  Meeting payments' half of financial-record retention: booking payments and
  the host's connected account. `Tymeslot.FinancialRetention` runs it inside its
  own transaction, and holds the rules it follows.
  """

  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.ConnectAccountQueries
  alias Tymeslot.MeetingPayments.ConnectAccountRetirement
  alias Tymeslot.MeetingPayments.SettlingPaymentQueries

  @doc """
  Scrubs the attendee details from every booking payment of the host's,
  keeping the host's own snapshot, and soft-deletes their connected
  account, scheduling the revocation of Tymeslot's access to it. A payment
  of theirs still settling is marked to be refunded on arrival, which the
  revocation waits for.
  """
  @spec anonymise_host(integer(), DateTime.t()) :: :ok
  def anonymise_host(user_id, %DateTime{} = now) when is_integer(user_id) do
    # The account before its payments, the order `ConnectAccountRetirement`
    # locks them in.
    account = ConnectAccountQueries.lock_live_for_user(user_id)
    SettlingPaymentQueries.mark_refund_on_arrival_for_host(user_id, now)
    BookingPaymentQueries.anonymise_for_host(user_id, now)
    ConnectAccountQueries.soft_delete_for_user(user_id, now)
    ConnectAccountRetirement.schedule_revocation(account)
  end

  @doc """
  Deletes deleted hosts' booking payments dated before `cutoff`, and scrubs
  the attendee details from the rest.
  """
  @spec purge_before(DateTime.t(), DateTime.t()) :: %{
          booking_payments_deleted: non_neg_integer(),
          booking_payment_attendees_scrubbed: non_neg_integer()
        }
  def purge_before(%DateTime{} = cutoff, %DateTime{} = updated_at) do
    {deleted, _rows} = BookingPaymentQueries.delete_retained_before(cutoff)
    {scrubbed, _rows} = BookingPaymentQueries.scrub_attendees_before(cutoff, updated_at)
    %{booking_payments_deleted: deleted, booking_payment_attendees_scrubbed: scrubbed}
  end
end
