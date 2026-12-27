defmodule Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.AccountUpdated do
  @moduledoc """
  Handler for the Stripe `account.updated` Connect event.

  Delegates the heavy lifting to `Tymeslot.MeetingPayments.ConnectAccounts.apply_account_event/2`,
  which owns the ordering via `last_account_event_at` and the
  `disabled_reason`/`charges_enabled` reconciliation. The webhook layer
  unwraps the Stripe envelope, passing the account plus the
  **event envelope's** `created` as the ordering timestamp.

  A repeated event is dropped before it gets here
  (`Tymeslot.Payments.Webhooks.Idempotency`). One that does reach it again
  only sets the same state: an event of the same second as the last one
  applied is applied, an older one is not, and either way the account is then
  read afresh.
  """

  @behaviour Tymeslot.Payments.Behaviours.WebhookHandler

  alias Tymeslot.MeetingPayments.ConnectAccounts
  alias Tymeslot.MeetingPayments.Providers.Stripe.Objects
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.Envelope
  alias Tymeslot.MeetingPayments.Telemetry
  alias Tymeslot.Payments.Behaviours.WebhookHandler

  @event_type "account.updated"

  @impl WebhookHandler
  @spec handle(map()) :: WebhookHandler.result()
  def handle(%{"data" => %{"object" => %{"id" => account_id} = object}} = event)
      when is_binary(account_id) do
    Telemetry.span_webhook(@event_type, fn -> update(object, event) end)
  end

  def handle(_malformed), do: Envelope.invalid(@event_type)

  defp update(object, event) do
    case object |> Objects.account() |> ConnectAccounts.apply_account_event(event_time(event)) do
      :ok -> {:ok, :ok}
      {:error, reason} -> {{:error, :retry_later, reason}, :error}
    end
  end

  # Order events by the event envelope's `created` (the event emission time),
  # NOT the account object's `created`. The account object's `created` is the
  # account-creation timestamp — identical across every account.updated event —
  # so keying ordering off it would drop every update after the first.
  #
  # A missing envelope `created` falls back to the Unix epoch so any subsequent
  # event with a genuine timestamp is always considered newer and never
  # rejected as stale.
  defp event_time(%{"created" => created}) when is_integer(created),
    do: DateTime.from_unix!(created)

  defp event_time(_missing), do: DateTime.from_unix!(0)
end
