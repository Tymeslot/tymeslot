defmodule Tymeslot.MeetingPayments.Providers.Stripe.Objects do
  @moduledoc """
  Reads the objects Stripe returns and sends in webhooks as the domain's
  `Tymeslot.MeetingPayments.Provider` structs.
  """

  alias Tymeslot.MeetingPayments.Provider.Account
  alias Tymeslot.MeetingPayments.Provider.Charge
  alias Tymeslot.MeetingPayments.Provider.Checkout
  alias Tymeslot.MeetingPayments.Provider.Dispute
  alias Tymeslot.MeetingPayments.Provider.Refund

  # A refund still `pending` or `requires_action` at Stripe is money
  # committed there, so it counts as made.
  @refund_states %{
    "succeeded" => :committed,
    "pending" => :committed,
    "requires_action" => :committed,
    "failed" => :failed,
    "canceled" => :canceled
  }

  # An inquiry ends without a chargeback as `warning_closed` (it lapsed or
  # was answered) or `prevented` (it was stopped first); neither takes any
  # money, so they resolve as `won` does. Any other status is a live dispute
  # (`warning_needs_response`, `warning_under_review`, `needs_response`,
  # `under_review`) or one Stripe does not document.
  @dispute_outcomes %{
    "won" => :won,
    "warning_closed" => :won,
    "prevented" => :won,
    "lost" => :lost
  }

  @doc "A Checkout Session."
  @spec checkout(map()) :: Checkout.t()
  def checkout(session) do
    %Checkout{
      id: session["id"],
      state: checkout_state(session),
      url: session["url"],
      reference: session["client_reference_id"],
      payment_id: session["payment_intent"],
      amount_cents: session["amount_total"],
      currency: session["currency"]
    }
  end

  # A session is `complete` as soon as the attendee has finished it, which for
  # an asynchronous payment method (SEPA Direct Debit, say) is days before
  # its `payment_status` turns `paid`.
  defp checkout_state(%{"payment_status" => "paid"}), do: :paid
  defp checkout_state(%{"status" => "expired"}), do: :expired
  defp checkout_state(%{"status" => "complete"}), do: :processing
  defp checkout_state(_session), do: :open

  @doc """
  A refund. The charge's refunded total is read where the charge is expanded
  in it.
  """
  @spec refund(map()) :: Refund.t()
  def refund(refund) do
    metadata = metadata(refund)

    %Refund{
      id: refund["id"],
      state: Map.get(@refund_states, refund["status"], :unknown),
      charge_id: charge_id(refund["charge"]),
      payment_id: refund["payment_intent"],
      amount_cents: refund["amount"],
      created_at: created_at(refund),
      row_id: metadata["tymeslot_refund_id"],
      booking_payment_id: metadata["booking_payment_id"],
      charge_refunded_cents: charge_refunded(refund["charge"])
    }
  end

  defp charge_id(%{"id" => id}), do: id
  defp charge_id(id) when is_binary(id), do: id
  defp charge_id(_absent), do: nil

  defp charge_refunded(%{"amount_refunded" => total}) when is_integer(total), do: total
  defp charge_refunded(_not_expanded), do: nil

  defp created_at(%{"created" => created}) when is_integer(created),
    do: DateTime.from_unix!(created)

  defp created_at(_refund), do: nil

  defp metadata(%{"metadata" => %{} = metadata}), do: metadata
  defp metadata(_refund), do: %{}

  @doc """
  A charge with its refunds: embedded in it at older API versions, and `nil`
  otherwise.
  """
  @spec charge(map()) :: Charge.t()
  def charge(charge) do
    %Charge{
      charge_id: charge["id"],
      payment_id: charge["payment_intent"],
      refunded_cents: charge["amount_refunded"] || 0,
      refunds: embedded_refunds(charge)
    }
  end

  defp embedded_refunds(%{"refunds" => %{"data" => refunds}}) when is_list(refunds),
    do: Enum.map(refunds, &refund/1)

  defp embedded_refunds(_charge), do: nil

  @doc "A dispute, its status read as the outcome it settles."
  @spec dispute(map()) :: Dispute.t()
  def dispute(dispute) do
    %Dispute{
      id: dispute["id"],
      charge_id: dispute["charge"],
      payment_id: dispute["payment_intent"],
      amount_cents: dispute["amount"],
      reason: dispute["reason"],
      status: dispute["status"],
      outcome: Map.get(@dispute_outcomes, dispute["status"])
    }
  end

  @doc "A connected account."
  @spec account(map()) :: Account.t()
  def account(account) do
    %Account{
      provider: :stripe,
      id: account["id"],
      country: account["country"],
      default_currency: account["default_currency"],
      charges_enabled: account["charges_enabled"],
      payouts_enabled: account["payouts_enabled"],
      details_submitted: account["details_submitted"],
      disabled_reason: get_in(account, ["requirements", "disabled_reason"])
    }
  end
end
