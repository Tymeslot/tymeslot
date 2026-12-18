defmodule Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.Envelope do
  @moduledoc """
  Opens a Connect event for the handler that acts on it: the envelope's id
  and `account` with the object it carries, read as one of the domain's
  structs (`Providers.Stripe.Objects`), become a `Provider.Event`.

  An envelope that names no event, or whose object the reader refuses, is
  answered `:invalid_event`, which no redelivery can change.
  """

  alias Tymeslot.MeetingPayments.Provider.Event
  alias Tymeslot.MeetingPayments.Telemetry
  alias Tymeslot.Payments.Behaviours.WebhookHandler

  @doc """
  Hands `envelope` to `handle` as an event of `type`. `read` turns the
  envelope's `data.object` into a struct, or returns `:error` for one it
  cannot use.

  `type` is given rather than read from the envelope: Stripe sends some
  objects under two names, and both are counted under the one the handler is
  known by. The name sent is kept beside it, for logs and alerts.
  """
  @spec open(
          map(),
          String.t(),
          (map() -> struct() | :error),
          (Event.t() -> WebhookHandler.result())
        ) :: WebhookHandler.result()
  def open(envelope, type, read, handle) do
    with %{"id" => id, "data" => %{"object" => %{} = object}} <- envelope,
         read_object when is_struct(read_object) <- read.(object) do
      handle.(%Event{
        provider: :stripe,
        id: id,
        type: type,
        account_id: envelope["account"],
        object: read_object,
        sent_as: envelope["type"]
      })
    else
      _malformed -> invalid(type)
    end
  end

  @doc "The answer to a malformed event of `type`, counted as a failed delivery."
  @spec invalid(String.t()) :: WebhookHandler.result()
  def invalid(type),
    do: Telemetry.span_webhook(type, fn -> {{:error, :permanent, :invalid_event}, :error} end)
end
