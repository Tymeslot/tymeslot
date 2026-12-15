defmodule Tymeslot.Payments.Behaviours.WebhookRegistry do
  @moduledoc """
  Names the handler for each Stripe event type an endpoint receives
  (`Tymeslot.Payments.Webhooks.Ingress`).

  `handler_for/1` answers with a
  `Tymeslot.Payments.Behaviours.WebhookHandler`, with `:ignore` for a type
  the endpoint receives but deliberately takes no action on, or with `nil` for
  one it does not know. Both of the latter are acknowledged without a handler
  running; they differ only in how they are logged.
  """

  @callback handler_for(event_type :: String.t()) :: module() | :ignore | nil
end
