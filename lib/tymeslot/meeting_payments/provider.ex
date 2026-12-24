defmodule Tymeslot.MeetingPayments.Provider do
  @moduledoc """
  What meeting payments need of a payment provider.

  A provider takes a host's attendees' money on the host's own account with
  it. The domain (opening a checkout, completing a booking once it is paid,
  refunds, disputes) speaks only the structs below this module and the
  callbacks here; a provider's module turns them into its own API's calls,
  and its answers back. `Tymeslot.MeetingPayments.Providers` finds the module
  for a payment or an account.

  ## Adding a provider

    1. Add its key to `Tymeslot.MeetingPayments.ProviderKey` and, in a
       migration, to the `provider_must_be_known` constraints of
       `connect_accounts` and `booking_payments`; and its module,
       implementing this behaviour, to `Tymeslot.MeetingPayments.Providers`.
    2. Give hosts a way to connect an account. How that happens is the
       provider's own (`Providers.Stripe.Onboarding` is Stripe's OAuth flow);
       it ends with a `connect_accounts` row naming the provider, whose
       currency and `charges_enabled` decide whether paid bookings are
       offered.
    3. Receive its webhooks on an endpoint of its own, verify them, and
       translate each into a `Provider.Event` for the handler in
       `Tymeslot.MeetingPayments.Webhooks` that acts on it
       (`Providers.Stripe.Webhooks.WebhookRegistry` lists the modules that do so
       for Stripe's).

  ## Identifiers

  A provider names four things, each kept on the payment's row as the opaque
  string it gave:

    * the checkout, the page the attendee pays on;
    * the payment, which the checkout creates (Stripe's PaymentIntent);
    * the charge, the money taken, which refunds and disputes refer to;
    * the account of the host that all three belong to.

  A provider that has one identifier for several of them returns it for each.

  ## Errors

  A callback that fails returns `{:error, reason}` with a reason of the
  provider's own. The domain never looks inside one: it asks `error_kind/1`,
  `refund_failure/2` or `refund_read_failure/1` what to do about it.
  """

  alias Tymeslot.MeetingPayments.Provider.Account
  alias Tymeslot.MeetingPayments.Provider.Checkout
  alias Tymeslot.MeetingPayments.Provider.CheckoutRequest
  alias Tymeslot.MeetingPayments.Provider.Refund
  alias Tymeslot.MeetingPayments.Provider.RefundRequest
  alias Tymeslot.MeetingPayments.RefundOutcome

  @type account_id :: String.t() | nil
  @type reason :: term()

  @typedoc """
  What a failed call means for whoever made it:

    * `:transient`: a later call may succeed (no answer, a conflict, a rate
      limit, a fault at the provider);
    * `:refused`: the provider turned the call down, and would again;
    * `:other`: the call was never judged by the provider, as when no
      credentials are configured.
  """
  @type error_kind :: :transient | :refused | :other

  @doc "Whether this deployment holds real credentials for the provider."
  @callback configured?() :: boolean()

  @doc "Where a host signs in to the provider to look after their account."
  @callback dashboard_url() :: String.t()

  @doc """
  Opens a checkout for the attendee to pay on. Repeating a request with the
  same `intent` opens no second checkout.
  """
  @callback open_checkout(CheckoutRequest.t()) :: {:ok, Checkout.t()} | {:error, reason()}

  @callback fetch_checkout(checkout_id :: String.t(), account_id()) ::
              {:ok, Checkout.t()} | {:error, reason()}

  @doc """
  Ends an open checkout, so it can no longer be paid. One no longer open is
  an error, which `fetch_checkout/2` tells apart from a failure.
  """
  @callback expire_checkout(checkout_id :: String.t(), account_id()) :: :ok | {:error, reason()}

  @doc """
  The type of the event the provider sends for a checkout paid or expired,
  under which a checkout settled by polling is reported too.
  """
  @callback checkout_event_type(:paid | :expired) :: String.t()

  @doc """
  The charge a payment took, or `{:error, :charge_not_available}` while it
  has none.
  """
  @callback fetch_charge_id(payment_id :: String.t(), account_id()) ::
              {:ok, String.t()} | {:error, :charge_not_available | reason()}

  @doc """
  The `CheckoutRequest` reference of the booking a payment was made for, read
  back from the provider, or `nil` for a payment that names none.
  """
  @callback fetch_booking_reference(payment_id :: String.t(), account_id()) ::
              {:ok, String.t() | nil} | {:error, reason()}

  @doc "The provider-hosted receipt of a charge, or `nil` when it has none."
  @callback fetch_receipt_url(charge_id :: String.t(), account_id()) ::
              {:ok, String.t() | nil} | {:error, reason()}

  @doc """
  Asks for a refund. A request repeated under the same `idempotency` returns
  the refund the first one made. `:deadline_ms` bounds how long the call may
  take.
  """
  @callback create_refund(RefundRequest.t(), deadline_ms: pos_integer()) ::
              {:ok, Refund.t()} | {:error, reason()}

  @callback fetch_refund(refund_id :: String.t(), account_id()) ::
              {:ok, Refund.t()} | {:error, reason()}

  @doc """
  The refunds made of a charge, each with the charge's refunded total.
  `more?` says whether the provider holds some it did not list.
  """
  @callback list_refunds(charge_id :: String.t(), account_id()) ::
              {:ok, %{refunds: [Refund.t()], more?: boolean()}} | {:error, reason()}

  @doc "Whether `term` has the form of the provider's refund ids."
  @callback refund_id?(term()) :: boolean()

  @doc """
  What a failed `create_refund/2` comes to. With `later_attempt: true` the
  request followed an earlier attempt's, whose refund the provider may not
  list yet.
  """
  @callback refund_failure(reason(), later_attempt: boolean()) :: RefundOutcome.failure()

  @doc """
  What a failed `fetch_refund/2` or `list_refunds/2` comes to for an attempt
  that has to know whether an earlier one refunded. Never `:failed`: the
  read says nothing about the refund, and failing it would free its share of
  the balance for a second one.
  """
  @callback refund_read_failure(reason()) :: RefundOutcome.read_failure()

  @callback fetch_account(account_id :: String.t()) :: {:ok, Account.t()} | {:error, reason()}

  @doc """
  Schedules the end of Tymeslot's access to the host's account, in
  `delay_seconds`. Called inside the transaction that removes the account's
  row, so it must only insert a job.
  """
  @callback schedule_revocation(account_id :: String.t(), delay_seconds :: non_neg_integer()) ::
              {:ok, term()} | {:error, term()}

  @doc """
  Drops the end of access `schedule_revocation/2` scheduled, if any: the
  host has ended the access at the provider.
  """
  @callback cancel_revocation(account_id :: String.t()) :: :ok

  @doc """
  Schedules a background read of the host's account in `delay_seconds`,
  recorded with `ConnectAccounts.resync/2`. It must only insert a job, as it
  is called inside a transaction.

  With no delay, repeating it within a minute does nothing while the first
  read has not finished. With one, only a read still to start stands in for
  it: one already running may have read the account too early.
  """
  @callback schedule_resync(account_id :: String.t(), delay_seconds :: non_neg_integer()) ::
              {:ok, term()} | {:error, term()}

  @callback error_kind(reason()) :: error_kind()

  @doc "What to log of a failed call, as Logger metadata; nothing confidential."
  @callback error_details(reason()) :: keyword()
end
