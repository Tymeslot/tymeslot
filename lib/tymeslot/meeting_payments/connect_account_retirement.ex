defmodule Tymeslot.MeetingPayments.ConnectAccountRetirement do
  @moduledoc """
  How a host's account leaves Tymeslot: the host disconnecting it
  (`disconnect/1`), the host removing Tymeslot at the provider
  (`handle_deauthorized/3`), and the revocation of the platform's access that
  follows a disconnect (`schedule_revocation/1`).

  `disconnect/1` and `handle_deauthorized/3` cancel the host's pending
  bookings and soft-delete the row in one transaction, recording the host's
  charge currency first, and announce the meetings they expired only once that
  transaction has committed. Deleting the host's account is a third way out,
  in `Tymeslot.MeetingPayments.DataRetention`: it soft-deletes the row and
  schedules the revocation, but records no charge currency, as the host is
  leaving.

  ## Payments still settling

  A checkout the attendee has finished with a slow method (a bank debit) can
  no longer be expired, and its money arrives days later or never. Its
  booking is released like the others, and the payment is marked to be
  refunded on arrival (`SettlingPaymentQueries`): whenever the money comes it
  goes back in full, and the booking never returns, reconnected account or
  not. That refund needs access to the account, so the revocation waits for
  it (`Workers.DeauthorizeConnectAccount`). A host who removes Tymeslot at
  the provider ends the access at once, so they are told which payments were
  in flight instead (`Tymeslot.Workers.SendSettlingPaymentsCutOff`).
  """

  require Logger

  alias Tymeslot.Bookings.SeatRelease
  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.ConnectAccountQueries
  alias Tymeslot.MeetingPayments.ConnectAccountSchema
  alias Tymeslot.MeetingPayments.Currency
  alias Tymeslot.MeetingPayments.HeldMeetings
  alias Tymeslot.MeetingPayments.OutstandingRefundQueries
  alias Tymeslot.MeetingPayments.Provider.Checkout
  alias Tymeslot.MeetingPayments.ProviderKey
  alias Tymeslot.MeetingPayments.Providers
  alias Tymeslot.MeetingPayments.SettlingPaymentQueries
  alias Tymeslot.MeetingPayments.Telemetry
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.SeatHolds
  alias Tymeslot.Meetings.SeatHoldSchema
  alias Tymeslot.Profiles
  alias Tymeslot.Repo
  alias Tymeslot.Workers.SendSettlingPaymentsCutOff

  # Checkouts live 30 minutes (`@session_expiry_seconds` in
  # `CheckoutSessions`), and one the provider failed to expire may still be
  # finished, whose automatic refund needs access to the account. By the end
  # of the delay every checkout has been paid, has ended, or is settling, and
  # a settling payment is waited for by the revocation itself.
  @revoke_delay_seconds 35 * 60

  @doc """
  Disconnects the host's account.

  Performs three steps in order so attendees cannot complete payment after
  the account is gone:

    1. Collect the host's pending booking_payments with an open checkout (no
       lock needed).
    2. Expire each open checkout with its provider, and read back one it
       refuses to expire, which may be finished with its money still on its
       way (HTTP calls, outside any DB transaction to avoid holding the
       connection open).
    3. Atomic transaction: lock the live account, then every booking_payment
       of the host's still pending, and mark each as `failed` (one a
       concurrent completion webhook has moved to `paid` is not among
       them), marked to be refunded on arrival when it
       is settling, transition the linked `awaiting_payment`
       meeting to `expired` (a group seat's payment releases its seat hold
       as `:failed` instead, never expiring the meeting other seats share),
       then soft-delete the connect_account row.

  A checkout is recorded under the same account lock
  (`CheckoutSessions`), so none is missed: one still being opened in step 3
  is refused when it comes to be attached to its failed payment, and one
  opened between steps 1 and 3 is expired after the transaction.

  The removal also schedules the revocation of Tymeslot's access to the
  host's account, 35 minutes later, or once every payment still settling has
  settled and been refunded (see `schedule_revocation/1`); a reconnection
  in the meantime cancels it in effect, since a connected account is left
  alone.

  Returns `{:ok, %{cancelled_count: n, outstanding_refunds_count: m}}` on
  success, `{:error, reason}` if the transaction fails.

  The disconnect is counted in telemetry (`connect` stage `:disconnected`)
  unless `report: false`, for a caller disconnecting on the host's behalf
  rather than at the host's request, as account deletion does.

  ## Outstanding refunds

  `outstanding_refunds_count` is measured before the soft delete and is not
  acted on: these are cancelled bookings whose money the host still holds, and
  disconnecting neither settles nor cancels them. It is reported because the
  disconnect is the moment the host loses the ability to issue them from
  Tymeslot (from here on only their provider's dashboard can settle them), so the
  caller can say so rather than let the obligation disappear quietly.

  ## Race with a completed checkout

  Step 3 reads the pending rows again under their locks, so a
  completion webhook that has already flipped a row to `paid`
  will not be overwritten, and
  `cancelled_count` reflects only the rows that were actually cancelled.

  If the webhook arrives *after* step 3, a payment marked to be refunded on
  arrival is refunded in full. Any other (a checkout still open when the
  provider failed to expire it) finds the meeting `expired` and the
  payment `failed`, and the money has been taken all the same, so
  `CheckoutCompleted` does not ignore it: it confirms the booking
  after all if the slot is still free (checked under the organiser's
  schedule lock), and refunds the payment in full on the connected account
  if the slot has been taken since, leaving the meeting expired.

  ## Checkout expiry failures

  Expiring a checkout is best-effort. If a call fails (network error, checkout
  already expired/completed) we log and continue: the meeting and
  booking_payment are cancelled locally regardless, so the attendee cannot
  complete the booking even if the checkout is still technically open.

  ## Paid meeting types are left alone

  Deliberately: `payment_required` and `price_cents` survive a disconnect so a
  host who reconnects gets their prices back instead of re-entering every one.
  The currency they were set in is recorded on the profile, so a reconnect
  cannot re-denominate them.
  The form does not clear them by omission
  (`Tymeslot.MeetingTypes.FormMapper.build_attrs/3`), the changeset does not
  fail unrelated saves over the stored flag
  (`Tymeslot.MeetingTypes.PaymentValidation.validate_changeset/2`), and
  `Bookings.Create` refuses a paid booking outright while charges are off, so nothing is taken
  in the meantime. Clearing them here, as `MeetingPayments.change_default_currency/2`
  does for a currency change, would destroy that state for the far more common
  case of a temporary disconnect.
  """
  @spec disconnect(user :: %{id: integer()}, opts :: [report: boolean()]) ::
          {:ok,
           %{cancelled_count: non_neg_integer(), outstanding_refunds_count: non_neg_integer()}}
          | {:error, term()}
  def disconnect(user, opts \\ []) do
    pending = BookingPaymentQueries.list_pending_for_host(user.id)
    outstanding = OutstandingRefundQueries.outstanding_refunds_summary_for_host(user.id)
    account = ConnectAccountQueries.live_for_user(user.id)

    closed = close_checkouts(pending, account)

    with {:ok, cancelled} <-
           user.id
           |> retire(closed, &schedule_revocation/1)
           |> announce_after_commit() do
      close_opened_meanwhile(cancelled, closed, account)

      if Keyword.get(opts, :report, true) and connected?(account),
        do: Telemetry.connect(:disconnected)

      {:ok, %{cancelled_count: length(cancelled), outstanding_refunds_count: outstanding.count}}
    end
  end

  # The placeholder row a started onboarding leaves has no account yet;
  # removing it is not a host disconnecting one.
  defp connected?(%ConnectAccountSchema{provider_account_id: id}), do: is_binary(id)
  defp connected?(nil), do: false

  @doc """
  Retires the live account `account_id` with `provider` after its host
  removed Tymeslot there (Stripe's `account.application.deauthorized`).

  Does what `disconnect/1` does, minus what that has made pointless: open
  checkout sessions are not expired (access is already gone) and no
  revocation is scheduled. The host's charge currency is still recorded.
  Payments known to be settling can no longer be refunded from here, so the
  host is emailed which they are, for them to refund.

  A revocation still pending from an earlier disconnect is dropped, as the
  access it was to end is gone.

  When no live row exists (a replay, or an account the host had disconnected
  already), only the email and the pending revocation are left to settle; the
  email is sent once. A no-op when the account was last connected after
  `event_at` (an event from before a reconnect). An event in the same
  second as the connection counts as applying. Both are checked again on the
  row locked inside the transaction, so a host who disconnects and reconnects
  another account while the event is handled keeps the new connection.
  """
  @spec handle_deauthorized(
          ProviderKey.t(),
          account_id :: String.t(),
          event_at :: DateTime.t()
        ) :: :ok | {:error, term()}
  def handle_deauthorized(provider, account_id, %DateTime{} = event_at) do
    case ConnectAccountQueries.by_provider_account(provider, account_id) do
      nil ->
        last = ConnectAccountQueries.last_by_provider_account(provider, account_id)
        if connected_after?(last, event_at), do: :ok, else: access_ended(provider, account_id)

      %ConnectAccountSchema{user_id: user_id} = account ->
        if connected_after?(account, event_at) do
          :ok
        else
          user_id
          |> retire(%{}, fn locked ->
            still_deauthorized!(locked, account_id, event_at)

            with {:error, reason} <- access_ended(provider, account_id),
                 do: Repo.rollback(reason)
          end)
          |> announce_after_commit()
          |> deauthorized_result()
        end
    end
  end

  defp deauthorized_result({:ok, _cancelled}), do: Telemetry.connect(:deauthorized)
  defp deauthorized_result({:error, :superseded}), do: :ok
  defp deauthorized_result({:error, _reason} = error), do: error

  # Runs on the row locked inside the transaction. A row that is gone, holds
  # another account, or was connected after the event has replaced the one the
  # event is about, so the whole retirement is rolled back.
  defp still_deauthorized!(locked, account_id, event_at) do
    case locked do
      %ConnectAccountSchema{provider_account_id: ^account_id} = account ->
        if connected_after?(account, event_at), do: Repo.rollback(:superseded), else: :ok

      _replaced_or_gone ->
        Repo.rollback(:superseded)
    end
  end

  # Without the access no payment can be refunded from here any more, so
  # there is nothing left for a pending revocation to wait for or to revoke.
  defp access_ended(provider, account_id) do
    with :ok <- tell_hosts_of_cut_off(provider, account_id),
         do: Providers.module_for(provider).cancel_revocation(account_id)
  end

  # One email per host: an account can have been connected by one host and
  # later by another, and neither may read of the other's attendees.
  defp tell_hosts_of_cut_off(provider, account_id) do
    provider
    |> SettlingPaymentQueries.list_awaited(account_id)
    |> Enum.filter(&is_nil(&1.host_deleted_at))
    |> Enum.group_by(& &1.host_user_id, & &1.id)
    |> Enum.reduce_while(:ok, fn {_host_user_id, ids}, :ok ->
      case ids |> SendSettlingPaymentsCutOff.new_for() |> Oban.insert() do
        {:ok, _job} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:cut_off_email_not_queued, reason}}}
      end
    end)
  end

  defp connected_after?(%ConnectAccountSchema{oauth_connected_at: %DateTime{} = at}, event_at),
    do: DateTime.after?(at, event_at)

  defp connected_after?(_account, _event_at), do: false

  # Cancels the pending bookings (`closed` is what `close_checkouts/2` said of
  # them) and soft-deletes the live row in one transaction, then hands the
  # removed row to `after_retire`, which runs in the same transaction.
  defp retire(user_id, closed, after_retire) do
    now = DateTime.utc_now(:second)

    Repo.transaction(fn ->
      cancelled = cancel_pending_bookings(user_id, closed, now)
      after_retire.(retire_connect_account(user_id, now))
      cancelled
    end)
  end

  @doc """
  Steps 1 to 3 of `disconnect/1` without the soft delete: expires the host's
  open checkouts and cancels their pending bookings, leaving the account in
  place. Used when a host's account is frozen pending
  deletion, so no attendee can still pay for a booking the host will never
  hold. A checkout that completes regardless, however late, is refunded by
  `CheckoutCompleted`; one still settling is marked here, since the
  disconnect that goes with the deletion finds no payment pending any more.

  Returns `{:ok, cancelled_count}`, or `{:error, reason}` if the transaction
  fails.
  """
  @spec cancel_pending_checkouts(user :: %{id: integer()}) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def cancel_pending_checkouts(user) do
    pending = BookingPaymentQueries.list_pending_for_host(user.id)
    account = ConnectAccountQueries.live_for_user(user.id)
    closed = close_checkouts(pending, account)
    now = DateTime.utc_now(:second)

    with {:ok, cancelled} <-
           fn -> cancel_pending_bookings(user.id, closed, now) end
           |> Repo.transaction()
           |> announce_after_commit() do
      close_opened_meanwhile(cancelled, closed, account)
      {:ok, length(cancelled)}
    end
  end

  # Must run inside a transaction: the row is locked so the currency recorded
  # is the one the row held when it was removed. Returns the row removed.
  defp retire_connect_account(user_id, now) do
    account = ConnectAccountQueries.lock_live_for_user(user_id)
    currency = account && account.default_currency

    if Currency.allowed?(currency), do: Profiles.record_last_charge_currency(user_id, currency)

    ConnectAccountQueries.soft_delete_for_user(user_id, now)
    account
  end

  @doc """
  Schedules the revocation of the platform's access to `account` with its
  provider, once any checkout still open on it can have ended. The
  revocation then waits for as long as a payment on the account is still to
  be refunded on arrival, up to two weeks
  (`Workers.DeauthorizeConnectAccount`).

  A later disconnect of the same account pushes back a revocation still
  pending, so the delay always runs from the most recent disconnect.

  Every account is revoked, including a legacy Stripe one the platform
  created before OAuth. Nothing is enqueued for `nil` or a row with no
  account yet.

  Must run inside the transaction that removes the row: a failed insert rolls
  the transaction back, so the row is never removed with no revocation
  scheduled.
  """
  @spec schedule_revocation(ConnectAccountSchema.t() | nil) :: :ok
  def schedule_revocation(%ConnectAccountSchema{provider_account_id: account_id} = account)
      when is_binary(account_id) do
    case Providers.module_for(account).schedule_revocation(account_id, @revoke_delay_seconds) do
      {:ok, _job} -> :ok
      {:error, reason} -> Repo.rollback({:revocation_not_scheduled, reason})
    end
  end

  def schedule_revocation(_account), do: :ok

  # Returns the payments cancelled and what each released (an
  # expired meeting, or a released seat hold), which is announced only once
  # the transaction has committed.
  #
  # The account is locked first, as a new payment is recorded under that lock:
  # every one recorded before it is read here, and none is added until the
  # transaction ends. The payments are then locked together, before any of the
  # meetings they hold.
  defp cancel_pending_bookings(user_id, closed, now) do
    ConnectAccountQueries.lock_live_for_user(user_id)

    user_id
    |> BookingPaymentQueries.lock_pending_for_host()
    |> Enum.reduce({[], []}, fn payment, {cancelled, released} ->
      case cancel_pending_booking(payment, Map.get(closed, payment.id, false), now) do
        {:ok, nil} -> {[payment | cancelled], released}
        {:ok, release} -> {[payment | cancelled], [release | released]}
        :skipped -> {cancelled, released}
      end
    end)
  end

  defp announce_after_commit({:ok, {result, released}}) do
    Enum.each(released, &announce_released/1)
    {:ok, result}
  end

  defp announce_after_commit({:error, _reason} = error), do: error

  defp announce_released({:seat, release}), do: SeatRelease.announce_released(release)
  defp announce_released(%MeetingSchema{} = meeting), do: HeldMeetings.announce_expired(meeting)

  # Cancel a pending booking_payment and, if it has a linked awaiting_payment
  # meeting, transition that meeting to expired so the slot is released.
  #
  # The meeting is locked only after the payment, the same order the webhooks
  # take their locks in.
  #
  # Returns `{:ok, expired_meeting | {:seat, release} | nil}` when the row
  # was cancelled, and :skipped when it could not be.
  # A settling payment is marked in the same transaction, whether the
  # provider said so while its checkout was closed (`settling?`) or an event
  # had by the time the row was claimed.
  defp cancel_pending_booking(payment, settling?, now) do
    case BookingPaymentQueries.cancel_if_pending(payment.id, now) do
      {:ok, :cancelled} ->
        SettlingPaymentQueries.mark_refund_on_arrival(payment.id, settling?, now)
        {:ok, payment |> BookingPaymentSchema.subject() |> expire_held()}

      {:ok, :skipped} ->
        :skipped

      {:error, reason} ->
        ErrorTracking.report_error(reason, nil, %{booking_payment_id: payment.id})
        :skipped
    end
  end

  # A meeting write that fails is logged and the cancellation stands: the
  # payment's own expiry event later expires a meeting
  # still awaiting payment behind a cancelled payment
  # (`Webhooks.FailAndExpire`).
  #
  # A seat payment releases its hold as `:failed` instead, the hold's meeting
  # locked before it (`SeatRelease.release_hold/2`), after the payment row
  # the cancellation above holds: the order every seat writer keeps. The
  # group meeting is only settled as a hold's release settles it, never
  # expired outright, as other seats may share it. A payment whose hold is
  # gone has nothing left to release.
  defp expire_held({:seat, nil}), do: nil

  defp expire_held({:seat, hold_id}) do
    with %SeatHoldSchema{} = hold <- SeatHolds.get(hold_id),
         {:ok, release} <- SeatRelease.release_hold(hold, :failed) do
      {:seat, release}
    else
      nil -> nil
      {:error, reason} -> log_meeting_expire_failure(reason, seat_hold_id: hold_id)
    end
  end

  defp expire_held({:series, series_id}) do
    case HeldMeetings.expire_series(series_id) do
      {:ok, :expired, first} -> first
      {:ok, :unchanged, _first_id} -> nil
      {:error, reason} -> log_meeting_expire_failure(reason, series_id: series_id)
    end
  end

  defp expire_held({:meeting, meeting_id}) do
    case HeldMeetings.expire(meeting_id) do
      {:ok, :expired, meeting} -> meeting
      {:ok, :unchanged} -> nil
      {:error, reason} -> log_meeting_expire_failure(reason, meeting_id: meeting_id)
    end
  end

  defp log_meeting_expire_failure(reason, ids) do
    Logger.warning(
      "Failed to expire the meeting of a cancelled checkout",
      [reason: LogFormat.reason(reason)] ++ ids
    )

    nil
  end

  # Expires each checkout, and maps its payment's id to whether the provider
  # says its money is still on its way. Isolated per checkout: one that raises
  # is logged like one that fails, so the rest are still expired and every
  # booking is still cancelled locally.
  defp close_checkouts(pending, account) do
    account_id = account && account.provider_account_id

    Map.new(pending, fn payment ->
      {payment.id, expire_checkout(payment, account_id) == :error and settling?(payment)}
    end)
  end

  # A checkout opened after the host's were listed was released with the rest
  # while still open, so it is closed here.
  defp close_opened_meanwhile(cancelled, closed, account) do
    opened =
      Enum.filter(cancelled, &(&1.provider_checkout_id && not is_map_key(closed, &1.id)))

    for {id, settling?} <- close_checkouts(opened, account),
        do:
          SettlingPaymentQueries.mark_refund_on_arrival(id, settling?, DateTime.utc_now(:second))
  end

  defp expire_checkout(%{provider_checkout_id: checkout_id} = payment, account_id) do
    case Providers.module_for(payment).expire_checkout(checkout_id, account_id) do
      :ok ->
        :ok

      {:error, reason} ->
        log_expire_failure(checkout_id, reason)
        :error
    end
  rescue
    exception ->
      log_expire_failure(checkout_id, exception)
      :error
  end

  # A checkout the provider will not return either is taken as not settling:
  # an event has normally said so already, and one saying so later is still
  # heard (`SettlingPaymentQueries.record_settling/2`).
  defp settling?(%{provider_checkout_id: checkout_id} = payment) do
    case Providers.module_for(payment).fetch_checkout(checkout_id, payment.provider_account_id) do
      {:ok, %Checkout{state: state}} ->
        state == :processing

      {:error, reason} ->
        log_unread(checkout_id, reason)
        false
    end
  rescue
    exception ->
      log_unread(checkout_id, exception)
      false
  end

  defp log_unread(checkout_id, reason) do
    Logger.warning("Could not read back a checkout that would not expire",
      session_id: checkout_id,
      reason: LogFormat.reason(reason)
    )
  end

  defp log_expire_failure(session_id, reason) do
    Logger.warning("Failed to expire Stripe checkout session",
      session_id: session_id,
      reason: LogFormat.reason(reason)
    )
  end
end
