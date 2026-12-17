defmodule Tymeslot.MeetingPayments.Telemetry do
  @moduledoc """
  Telemetry helpers for the meeting-payments context.

  These event families are emitted from this module so dashboards and
  log aggregators have a stable contract:

    * `[:tymeslot, :meeting_payments, :webhook, :received, :start | :stop | :exception]`
      — wraps every Connect webhook handler. The `:processed` metadata key
      on `:stop` distinguishes successful processing, idempotent replays,
      deliberately skipped events (e.g. an unpaid checkout session still
      settling) — which all still emit telemetry rather than short-circuit
      silently — and failures.
    * `[:tymeslot, :meeting_payments, :booking_payment, :status_changed]`
      — emitted whenever a `booking_payment` row's `status` field actually
      changes value. Carries the previous and new status atoms plus a
      coarse `reason` so dashboards can attribute funnel transitions.
    * `[:tymeslot, :meeting_payments, :booking_payment, :succeeded]`
      — a booking was paid. Carries the payment `currency` (one of
      `Currency.allowlist/0`, else `"other"`) and whether the meeting has a
      video room.
    * `[:tymeslot, :meeting_payments, :connect]` — a step of a host's Stripe
      Connect lifecycle: `stage` is `:started`, `:connected`, `:refused`,
      `:disconnected` or `:deauthorized`, and `reason` is `:none` or why a
      step was refused.
    * `[:tymeslot, :meeting_payments, :refund]` — the outcome of a refund
      attempt: `:refunded`, `:failed`, `:retrying` or `:stuck` (Stripe's
      refunds for the charge could not be listed, so the attempt cannot tell
      whether one was made).

  This module never queries the database itself; it just shapes telemetry
  payloads. Call sites pass the data they already have.
  """

  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.Currency

  @webhook_event [:tymeslot, :meeting_payments, :webhook, :received]
  @status_changed_event [:tymeslot, :meeting_payments, :booking_payment, :status_changed]
  @succeeded_event [:tymeslot, :meeting_payments, :booking_payment, :succeeded]
  @connect_event [:tymeslot, :meeting_payments, :connect]
  @refund_event [:tymeslot, :meeting_payments, :refund]

  @connect_refusals [
    :feature_disabled,
    :insufficient_plan,
    :feature_access_checker_failed,
    :oauth_not_configured,
    :reauthentication_required,
    :already_connected,
    :invalid_state,
    :expired_state,
    :user_mismatch,
    :state_already_used,
    :invalid_grant,
    :oauth_failed,
    :account_already_linked,
    :unsupported_currency,
    :cancelled
  ]

  @typedoc "Reason for a booking_payment status transition."
  @type status_change_reason ::
          :webhook_paid
          | :webhook_expired
          | :webhook_async_payment_failed
          | :webhook_charge_refunded
          | :webhook_dispute_created
          | :webhook_dispute_closed
          | :host_refund
          | :cancellation_refund
          | :approval_release_refund
          | :late_payment_refund
          | :series_host_refund
          | :external_refund
          | :legacy_refund
          | :webhook_refund_failed
          | :reconcile

  @typedoc "Webhook processing outcome surfaced as telemetry metadata."
  @type webhook_processed :: :ok | :idempotent_replay | :skipped | :error

  @typedoc "A step of a host's Stripe Connect lifecycle."
  @type connect_stage :: :started | :connected | :refused | :disconnected | :deauthorized

  @typedoc "Why a Connect step was refused; `:none` for every other stage."
  @type connect_reason ::
          :none
          | :feature_disabled
          | :insufficient_plan
          | :feature_access_checker_failed
          | :oauth_not_configured
          | :reauthentication_required
          | :already_connected
          | :invalid_state
          | :expired_state
          | :user_mismatch
          | :state_already_used
          | :invalid_grant
          | :oauth_failed
          | :account_already_linked
          | :unsupported_currency
          | :cancelled
          | :other

  @typedoc "How an attempt at a refund ended."
  @type refund_result :: :refunded | :failed | :retrying | :stuck

  @doc "Telemetry event prefix for webhook handlers."
  @spec webhook_event() :: [atom()]
  def webhook_event, do: @webhook_event

  @doc "Telemetry event for booking_payment status transitions."
  @spec status_changed_event() :: [atom()]
  def status_changed_event, do: @status_changed_event

  @doc """
  Wraps a webhook handler in a `:telemetry.span/3`. The supplied function
  must return `{result, processed}` where `processed` is one of
  `:ok | :idempotent_replay | :error`; only the `result` is returned to the
  caller. Replays still produce telemetry so traffic stays visible on
  operational dashboards even when most events short-circuit.
  """
  @spec span_webhook(String.t(), (-> {result, webhook_processed()})) :: result
        when result: term()
  def span_webhook(event_type, fun) when is_binary(event_type) and is_function(fun, 0) do
    metadata = %{event_type: event_type}

    :telemetry.span(@webhook_event, metadata, fn ->
      {result, processed} = fun.()
      {result, Map.put(metadata, :processed, processed)}
    end)
  end

  @doc """
  Emits a `[:tymeslot, :meeting_payments, :booking_payment, :status_changed]`
  event when, and only when, `from` and `to` differ. `from` may be `nil`
  for newly inserted rows; `nil → some_status` is treated as a transition.
  """
  @spec emit_status_changed(
          BookingPaymentSchema.status() | nil,
          BookingPaymentSchema.status() | nil,
          status_change_reason()
        ) :: :ok
  def emit_status_changed(from, to, reason)
      when is_atom(from) and is_atom(to) and is_atom(reason) do
    if from == to do
      :ok
    else
      :telemetry.execute(
        @status_changed_event,
        %{count: 1},
        %{from: from, to: to, reason: reason}
      )

      :ok
    end
  end

  @doc """
  Emits `[:tymeslot, :meeting_payments, :booking_payment, :succeeded]` for a
  paid booking. A currency outside `Currency.allowlist/0` (an account opened
  before the allowlist was enforced) is reported as `"other"`, so a stray
  code never becomes a series of its own.
  """
  @spec payment_succeeded(String.t() | nil, boolean()) :: :ok
  def payment_succeeded(currency, has_video?) when is_boolean(has_video?) do
    currency = if Currency.allowed?(currency), do: currency, else: "other"

    :telemetry.execute(@succeeded_event, %{count: 1}, %{currency: currency, has_video: has_video?})
  end

  @doc """
  Emits `[:tymeslot, :meeting_payments, :connect]` for `stage`. `reason` says
  why a `:refused` step was refused and is `:none` otherwise; a reason outside
  the set the Connect code returns is reported as `:other`.
  """
  @spec connect(connect_stage(), term()) :: :ok
  def connect(stage, reason \\ :none)
      when stage in [:started, :connected, :refused, :disconnected, :deauthorized] do
    :telemetry.execute(@connect_event, %{count: 1}, %{
      stage: stage,
      reason: connect_reason(reason)
    })
  end

  @doc """
  Emits the Connect event for the result of a step that can succeed or be
  refused: `stage` when it returned `{:ok, _}`, otherwise `:refused` with the
  error's reason. Returns `result` untouched.
  """
  @spec connect_result(result, :started | :connected) :: result when result: term()
  def connect_result({:ok, _value} = result, stage) do
    connect(stage)
    result
  end

  def connect_result({:error, reason} = result, _stage) do
    connect(:refused, reason)
    result
  end

  @doc "Emits `[:tymeslot, :meeting_payments, :refund]` with the outcome of one attempt."
  @spec refund(refund_result()) :: :ok
  def refund(result) when result in [:refunded, :failed, :retrying, :stuck] do
    :telemetry.execute(@refund_event, %{count: 1}, %{result: result})
  end

  defp connect_reason(:none), do: :none
  defp connect_reason(reason) when reason in @connect_refusals, do: reason
  defp connect_reason(_reason), do: :other
end
