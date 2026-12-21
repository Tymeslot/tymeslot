defmodule Tymeslot.MeetingPayments.Providers.Stripe.Refunds do
  @moduledoc """
  Stripe refunds for `Tymeslot.MeetingPayments.Provider`'s refunds, made on
  the host's connected account.

  Every call asks for the charge expanded, so each refund carries the
  charge's refunded total (`amount_refunded`).
  """

  alias Tymeslot.Integrations.Stripe.IdempotencyKey
  alias Tymeslot.Integrations.Stripe.Refunds, as: StripeRefunds
  alias Tymeslot.MeetingPayments.Provider.Refund
  alias Tymeslot.MeetingPayments.Provider.RefundRequest
  alias Tymeslot.MeetingPayments.Providers.Stripe.Objects

  # One page; a booking payment sees nowhere near this many refunds.
  @list_limit 100

  @doc "Asks for a refund, under the key its `idempotency` names."
  @spec create(RefundRequest.t(), deadline_ms: pos_integer()) ::
          {:ok, Refund.t()} | {:error, term()}
  def create(%RefundRequest{} = request, opts) do
    request
    |> params()
    |> StripeRefunds.create(
      connect_account: request.account_id,
      idempotency_key: idempotency_key(request.idempotency),
      deadline_ms: opts[:deadline_ms]
    )
    |> read()
  end

  @doc "Reads a refund as it stands now."
  @spec fetch(String.t(), String.t() | nil) :: {:ok, Refund.t()} | {:error, term()}
  def fetch(refund_id, account_id) do
    refund_id
    |> StripeRefunds.retrieve(%{expand: ["charge"]}, connect_account: account_id)
    |> read()
  end

  @doc "Lists the refunds of a charge, one page of them."
  @spec list(String.t(), String.t() | nil) ::
          {:ok, %{refunds: [Refund.t()], more?: boolean()}} | {:error, term()}
  def list(charge_id, account_id) do
    params = %{charge: charge_id, limit: @list_limit, expand: ["data.charge"]}

    case StripeRefunds.list(params, connect_account: account_id) do
      {:ok, %{"data" => refunds} = page} when is_list(refunds) ->
        {:ok, %{refunds: Enum.map(refunds, &Objects.refund/1), more?: page["has_more"] == true}}

      {:error, _reason} = error ->
        error
    end
  end

  defp read({:ok, refund}), do: {:ok, Objects.refund(refund)}
  defp read({:error, _reason} = error), do: error

  # Stripe refuses a key reused with different params, so a replayed key needs
  # exactly the request first made under it.
  defp idempotency_key({:key, key}), do: key

  defp idempotency_key({:attempt, row_id, key_attempt}),
    do: IdempotencyKey.for_intent(:refund, row_id, key_attempt)

  defp params(request) do
    %{
      charge: request.charge_id,
      amount: request.amount_cents,
      metadata: metadata(request),
      expand: ["charge"]
    }
    |> put_reason(request.reason)
    |> put_refund_application_fee(request)
  end

  defp metadata(%{row_id: nil, metadata: metadata}), do: metadata

  defp metadata(%{row_id: row_id, metadata: metadata}),
    do: Map.put(metadata, :tymeslot_refund_id, row_id)

  # Stripe rejects a blank `reason` ("cannot be unset"), so it is sent only
  # when there is one.
  defp put_reason(params, reason) when is_binary(reason) and reason != "",
    do: Map.put(params, :reason, reason)

  defp put_reason(params, _reason), do: params

  # Stripe errors if asked to refund an application fee never collected.
  defp put_refund_application_fee(params, %{refund_application_fee?: true}),
    do: Map.put(params, :refund_application_fee, true)

  defp put_refund_application_fee(params, _request), do: params
end
