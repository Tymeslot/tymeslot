defmodule Tymeslot.FakePaymentProvider do
  @moduledoc """
  A payment provider that is not Stripe, for proving that meeting payments
  need nothing of a provider but `Tymeslot.MeetingPayments.Provider`.

  `install/1` puts it in place of the registered providers for the calling
  test and the processes working for it. Every call is sent to that test as
  `{:payment_provider, callback, args}` and answered with a default that lets
  the flow go on, or by the function given for that callback:

      FakePaymentProvider.install(create_refund: fn _request, _opts -> {:error, :declined} end)

  It stands under the key `:stripe`, the only one a row can record, so code
  that asks for `:stripe` by name instead of the payment's own provider is
  answered by it too, and goes unnoticed.
  """

  @behaviour Tymeslot.MeetingPayments.Provider

  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 2]

  alias Tymeslot.AppEnv
  alias Tymeslot.MeetingPayments.Provider
  alias Tymeslot.MeetingPayments.Provider.Checkout
  alias Tymeslot.MeetingPayments.Provider.Refund

  @doc "Answers every provider call of the calling test, with `answers` first."
  @spec install(keyword(fun())) :: :ok
  def install(answers \\ []) do
    with_scoped_config(:tymeslot,
      meeting_payment_providers: %{stripe: __MODULE__},
      fake_payment_provider: {self(), Map.new(answers)}
    )
  end

  @impl Provider
  def configured?, do: answer(:configured?, [], fn -> true end)

  @impl Provider
  def dashboard_url, do: "https://provider.example/dashboard"

  @impl Provider
  def open_checkout(request) do
    answer(:open_checkout, [request], fn request ->
      {:ok,
       %Checkout{
         id: "checkout_" <> request.reference,
         state: :open,
         url: "https://provider.example/pay/" <> request.reference,
         reference: request.reference
       }}
    end)
  end

  @impl Provider
  def fetch_checkout(checkout_id, account_id) do
    answer(:fetch_checkout, [checkout_id, account_id], fn id, _account_id ->
      {:ok, %Checkout{id: id, state: :open}}
    end)
  end

  @impl Provider
  def expire_checkout(checkout_id, account_id),
    do: answer(:expire_checkout, [checkout_id, account_id], fn _id, _account_id -> :ok end)

  @impl Provider
  def checkout_event_type(:paid), do: "checkout.settled"
  def checkout_event_type(:expired), do: "checkout.lapsed"

  @impl Provider
  def fetch_charge_id(payment_id, account_id) do
    answer(:fetch_charge_id, [payment_id, account_id], fn id, _account_id ->
      {:ok, "charge_of_" <> id}
    end)
  end

  @impl Provider
  def fetch_booking_reference(payment_id, account_id) do
    answer(:fetch_booking_reference, [payment_id, account_id], fn _id, _account_id ->
      {:ok, nil}
    end)
  end

  @impl Provider
  def fetch_receipt_url(charge_id, account_id) do
    answer(:fetch_receipt_url, [charge_id, account_id], fn id, _account_id ->
      {:ok, "https://provider.example/receipts/" <> id}
    end)
  end

  @impl Provider
  def create_refund(request, opts) do
    answer(:create_refund, [request, opts], fn request, _opts ->
      {:ok,
       %Refund{
         id: "refund_of_" <> request.charge_id,
         state: :committed,
         charge_id: request.charge_id,
         amount_cents: request.amount_cents,
         created_at: DateTime.utc_now(:second),
         row_id: request.row_id,
         charge_refunded_cents: request.amount_cents
       }}
    end)
  end

  @impl Provider
  def fetch_refund(refund_id, account_id) do
    answer(:fetch_refund, [refund_id, account_id], fn _id, _account_id ->
      {:error, :unknown_refund}
    end)
  end

  @impl Provider
  def list_refunds(charge_id, account_id) do
    answer(:list_refunds, [charge_id, account_id], fn _id, _account_id ->
      {:ok, %{refunds: [], more?: false}}
    end)
  end

  @impl Provider
  def refund_id?("refund_" <> _id), do: true
  def refund_id?(_term), do: false

  @impl Provider
  def refund_failure(reason, opts) do
    answer(:refund_failure, [reason, opts], fn reason, _opts ->
      {:failed, Atom.to_string(reason)}
    end)
  end

  @impl Provider
  def refund_read_failure(reason),
    do: answer(:refund_read_failure, [reason], fn reason -> {:retry, reason} end)

  @impl Provider
  def fetch_account(account_id),
    do: answer(:fetch_account, [account_id], fn _account_id -> {:error, :unknown_account} end)

  @impl Provider
  def schedule_revocation(account_id, delay_seconds) do
    answer(:schedule_revocation, [account_id, delay_seconds], fn _account_id, _delay ->
      {:ok, :scheduled}
    end)
  end

  @impl Provider
  def cancel_revocation(account_id),
    do: answer(:cancel_revocation, [account_id], fn _account_id -> :ok end)

  @impl Provider
  def schedule_resync(account_id, delay_seconds) do
    answer(:schedule_resync, [account_id, delay_seconds], fn _account_id, _delay ->
      {:ok, :scheduled}
    end)
  end

  @impl Provider
  def error_kind(reason), do: answer(:error_kind, [reason], fn _reason -> :refused end)

  @impl Provider
  def error_details(_reason), do: []

  defp answer(callback, args, default) do
    {test, answers} = AppEnv.get_env(:tymeslot, :fake_payment_provider, nil)
    send(test, {:payment_provider, callback, args})
    apply(Map.get(answers, callback, default), args)
  end
end
