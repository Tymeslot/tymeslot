defmodule Tymeslot.MeetingPayments.Providers.Stripe do
  @moduledoc """
  Stripe as a meeting payments provider: direct charges on the host's own
  connected account, through Stripe Checkout.

  The API itself is `Tymeslot.Integrations.Stripe`. This module and the ones
  below it turn the domain's requests into Stripe's parameters, and Stripe's
  objects (`Objects`) and errors into the domain's terms.

  Stripe's payment is a PaymentIntent and its checkout a Checkout Session.
  """

  @behaviour Tymeslot.MeetingPayments.Provider

  alias Tymeslot.Integrations.Stripe, as: StripeAPI
  alias Tymeslot.Integrations.Stripe.Accounts
  alias Tymeslot.Integrations.Stripe.Charges
  alias Tymeslot.Integrations.Stripe.Error, as: StripeError
  alias Tymeslot.Integrations.Stripe.PaymentIntents
  alias Tymeslot.MeetingPayments.Provider
  alias Tymeslot.MeetingPayments.Providers.Stripe.Checkouts
  alias Tymeslot.MeetingPayments.Providers.Stripe.Objects
  alias Tymeslot.MeetingPayments.Providers.Stripe.RefundFailure
  alias Tymeslot.MeetingPayments.Providers.Stripe.Refunds
  alias Tymeslot.MeetingPayments.Workers.DeauthorizeConnectAccount
  alias Tymeslot.MeetingPayments.Workers.ResyncConnectAccount

  # A `STRIPE_SECRET_KEY` was supplied, and is not the placeholder dev and
  # test run with.
  @impl Provider
  def configured? do
    case StripeAPI.secret_key() do
      nil -> false
      "sk_test_fake" -> false
      _real -> true
    end
  end

  # The Stripe dashboard always lives at this canonical URL.
  @impl Provider
  def dashboard_url, do: "https://dashboard.stripe.com/"

  @impl Provider
  defdelegate open_checkout(request), to: Checkouts, as: :open

  @impl Provider
  defdelegate fetch_checkout(session_id, account_id), to: Checkouts, as: :fetch

  @impl Provider
  defdelegate expire_checkout(session_id, account_id), to: Checkouts, as: :expire

  @impl Provider
  def checkout_event_type(:paid), do: "checkout.session.completed"
  def checkout_event_type(:expired), do: "checkout.session.expired"

  # An intent names its charge as `latest_charge`, which only an expanded
  # retrieval is sure to return.
  @impl Provider
  def fetch_charge_id(intent_id, account_id) do
    with {:ok, intent} <-
           PaymentIntents.retrieve(intent_id, %{expand: ["latest_charge"]},
             connect_account: account_id
           ),
         do: latest_charge(intent)
  end

  defp latest_charge(%{"latest_charge" => %{"id" => id}}) when is_binary(id), do: {:ok, id}
  defp latest_charge(%{"latest_charge" => id}) when is_binary(id), do: {:ok, id}
  defp latest_charge(_intent), do: {:error, :charge_not_available}

  @impl Provider
  def fetch_booking_reference(intent_id, account_id) do
    with {:ok, intent} <- PaymentIntents.retrieve(intent_id, %{}, connect_account: account_id),
         do: {:ok, Checkouts.reference_from_metadata(intent)}
  end

  @impl Provider
  def fetch_receipt_url(charge_id, account_id) do
    case Charges.retrieve(charge_id, connect_account: account_id) do
      {:ok, %{"receipt_url" => url}} when is_binary(url) and url != "" -> {:ok, url}
      {:ok, _other} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl Provider
  defdelegate create_refund(request, opts), to: Refunds, as: :create

  @impl Provider
  defdelegate fetch_refund(refund_id, account_id), to: Refunds, as: :fetch

  @impl Provider
  defdelegate list_refunds(charge_id, account_id), to: Refunds, as: :list

  @impl Provider
  def refund_id?("re_" <> _id), do: true
  def refund_id?("pyr_" <> _id), do: true
  def refund_id?(_term), do: false

  @impl Provider
  defdelegate refund_failure(reason, opts), to: RefundFailure, as: :of_request

  @impl Provider
  defdelegate refund_read_failure(reason), to: RefundFailure, as: :of_read

  @impl Provider
  def fetch_account(account_id) do
    with {:ok, account} <- Accounts.retrieve_connected(account_id),
         do: {:ok, Objects.account(account)}
  end

  @impl Provider
  defdelegate schedule_revocation(account_id, delay_seconds),
    to: DeauthorizeConnectAccount,
    as: :schedule

  @impl Provider
  defdelegate cancel_revocation(account_id), to: DeauthorizeConnectAccount, as: :cancel_waiting

  @impl Provider
  defdelegate schedule_resync(account_id, delay_seconds), to: ResyncConnectAccount, as: :schedule

  @impl Provider
  def error_kind(%StripeError{} = error),
    do: if(StripeError.retryable?(error), do: :transient, else: :refused)

  def error_kind(_reason), do: :other

  @impl Provider
  def error_details(%StripeError{} = error),
    do: [
      operation: error.operation,
      status: error.status,
      code: error.code,
      request_id: error.request_id
    ]

  def error_details(_reason), do: []
end
