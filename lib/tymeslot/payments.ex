defmodule Tymeslot.Payments do
  @moduledoc """
  Entry point for Stripe webhook deliveries.

  Booking payments themselves belong to `Tymeslot.MeetingPayments`, and
  Stripe's API is reached through `Tymeslot.Integrations.Stripe` and its
  resource modules.
  """

  alias Tymeslot.Payments.Webhooks.Ingress

  @doc """
  Verifies and processes one Stripe webhook delivery to `endpoint`
  (`:platform` or `:connect`), reading that endpoint's signing secret from
  configuration. See `Tymeslot.Payments.Webhooks.Ingress.process/3` for the
  outcomes.
  """
  @spec process_webhook(Ingress.endpoint(), binary(), String.t() | nil) :: Ingress.result()
  defdelegate process_webhook(endpoint, raw_body, signature), to: Ingress, as: :process
end
