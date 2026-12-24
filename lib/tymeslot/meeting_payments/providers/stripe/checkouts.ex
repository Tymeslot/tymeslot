defmodule Tymeslot.MeetingPayments.Providers.Stripe.Checkouts do
  @moduledoc """
  Stripe Checkout Sessions for `Tymeslot.MeetingPayments.Provider`'s
  checkouts, created on the host's connected account.
  """

  alias Tymeslot.Integrations.Stripe.CheckoutSessions
  alias Tymeslot.Integrations.Stripe.IdempotencyKey
  alias Tymeslot.MeetingPayments.Provider.Checkout
  alias Tymeslot.MeetingPayments.Provider.CheckoutRequest
  alias Tymeslot.MeetingPayments.Providers.Stripe.Objects

  # The methods whose payment settles days after the checkout, by Stripe's
  # names: bank debits, vouchers and Pay by Bank. `payto` is one too, but the
  # pinned API version does not take it here, and Stripe refuses a session
  # naming a value it does not know. Bank transfers (`customer_balance`) are
  # offered only to a session opened with a `customer`, which none here is.
  @slow_method_types [
    "acss_debit",
    "au_becs_debit",
    "bacs_debit",
    "nz_bank_account",
    "sepa_debit",
    "us_bank_account",
    "boleto",
    "konbini",
    "multibanco",
    "oxxo",
    "pay_by_bank"
  ]

  @doc """
  Creates a session. An open payment-mode session carries
  `payment_intent: null`: Stripe creates the PaymentIntent only when the
  attendee pays.
  """
  @spec open(CheckoutRequest.t()) :: {:ok, Checkout.t()} | {:error, term()}
  def open(%CheckoutRequest{intent: {kind, id}} = request) do
    request
    |> session_params()
    |> CheckoutSessions.create(
      connect_account: request.account_id,
      idempotency_key: IdempotencyKey.for_intent(kind, id)
    )
    |> read()
  end

  @doc "Reads a session back."
  @spec fetch(String.t(), String.t() | nil) :: {:ok, Checkout.t()} | {:error, term()}
  def fetch(session_id, account_id),
    do: session_id |> CheckoutSessions.retrieve(connect_account: account_id) |> read()

  @doc """
  Expires an open session, which Stripe then reports as
  `checkout.session.expired`. Stripe refuses one that is no longer open.
  """
  @spec expire(String.t(), String.t() | nil) :: :ok | {:error, term()}
  def expire(session_id, account_id) do
    with {:ok, _session} <- CheckoutSessions.expire(session_id, connect_account: account_id),
         do: :ok
  end

  defp read({:ok, session}), do: {:ok, Objects.checkout(session)}
  defp read({:error, _reason} = error), do: error

  defp session_params(request) do
    %{
      mode: "payment",
      line_items: [
        %{
          price_data: %{
            currency: request.currency,
            unit_amount: request.unit_price_cents,
            product_data: %{name: request.product_name}
          },
          quantity: request.quantity
        }
      ],
      payment_intent_data: payment_intent_data(request),
      # These are direct charges on the host's connected account, so Stripe
      # issues the invoice in the host's name under their own tax settings,
      # which is what an attendee needs for expensing. Without this the
      # attendee gets only a charge receipt.
      invoice_creation: %{enabled: true},
      customer_email: request.customer_email,
      # The host's own Stripe settings decide which methods are offered; this
      # only takes some away. An empty list sends no parameter.
      excluded_payment_method_types: excluded_method_types(request),
      client_reference_id: request.reference,
      expires_at: DateTime.to_unix(request.expires_at),
      # Stripe fills the placeholder in, for the success URL only.
      success_url: with_session_id(request.success_url),
      cancel_url: request.cancel_url,
      locale: locale(request.locale)
    }
  end

  defp excluded_method_types(%{slow_methods?: true}), do: []
  defp excluded_method_types(%{slow_methods?: false}), do: @slow_method_types

  @doc "Stripe's names of the methods a checkout without slow methods leaves out."
  @spec slow_method_types() :: [String.t()]
  def slow_method_types, do: @slow_method_types

  defp with_session_id(url) do
    separator = if String.contains?(url, "?"), do: "&", else: "?"
    url <> separator <> "session_id={CHECKOUT_SESSION_ID}"
  end

  defp payment_intent_data(%{metadata: metadata, application_fee_cents: fee_cents}) do
    Map.merge(
      %{metadata: metadata},
      if(fee_cents > 0, do: %{application_fee_amount: fee_cents}, else: %{})
    )
  end

  @doc """
  The `CheckoutRequest` reference of the booking a PaymentIntent was made
  for, from the metadata the session copied onto it
  (`payment_intent_data.metadata`), so it is there from the first charge
  event on. A seat's intent names its meeting too, so the seat is read first.
  """
  @spec reference_from_metadata(map()) :: String.t() | nil
  def reference_from_metadata(%{"metadata" => metadata}), do: metadata_reference(metadata)
  def reference_from_metadata(_intent), do: nil

  defp metadata_reference(%{"seat_hold_id" => id}) when is_binary(id), do: "seat_hold:" <> id
  defp metadata_reference(%{"series_id" => id}) when is_binary(id), do: "series:" <> id
  defp metadata_reference(%{"meeting_id" => id}) when is_binary(id), do: id
  defp metadata_reference(_metadata), do: nil

  @doc """
  Maps a Tymeslot attendee locale to the closest Stripe-supported locale.
  Stripe accepts `auto` plus a curated list; we expose just the locales the
  app currently ships with.
  """
  @spec locale(String.t() | nil) :: String.t()
  def locale(nil), do: "auto"
  def locale("en"), do: "en"
  def locale("de"), do: "de"
  def locale("fr"), do: "fr"
  def locale("it"), do: "it"
  def locale("cs"), do: "cs"
  def locale("pl"), do: "pl"
  # The catalogue is registered as "pt" but written in Brazilian Portuguese
  # (see priv/gettext/GLOSSARY.pt.md §8), so the checkout follows the text.
  def locale("pt"), do: "pt-BR"
  # Stripe's plain "pt" is Portuguese as written in Portugal.
  def locale("pt_PT"), do: "pt"
  # Stripe also offers "es-419", but the catalogue is written as neutral Spanish
  # for Spain and Latin America alike (priv/gettext/GLOSSARY.es.md §7, §8).
  def locale("es"), do: "es"
  def locale("nl"), do: "nl"
  def locale(_other), do: "auto"
end
