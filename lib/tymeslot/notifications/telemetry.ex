defmodule Tymeslot.Notifications.Telemetry do
  @moduledoc """
  Telemetry events for the messages Tymeslot sends: the emails its jobs
  deliver, and the notifications it posts to a host's automation channels.

    * `[:tymeslot, :email, :job]` for every run of an email job, tagged with
      the email's `action` and how the run ended (`result`);
    * `[:tymeslot, :automation, :delivery]` for every run of a delivery job of
      a webhook, Slack or Telegram channel, tagged with the `channel`, the
      meeting `event_type` and the `result`;
    * `[:tymeslot, :automation, :channel_changed]` when a channel is
      switched on, off or deleted, with the `reason` it was switched off.

  Tags come from fixed sets: an action or event type that is not one of the
  known ones is `"other"`, and any other value outside its set is `:other`.
  """

  alias Tymeslot.Notifications.EmailActions
  alias Tymeslot.Notifications.EventTypes

  @typedoc """
  How a run of a job ended: `:delivered`, `:discarded` (given up on for
  good, an error on the last attempt included), `:snoozed` or `:retrying` (an
  error with attempts left). A channel delivery has no `:snoozed`: it counts
  as `:retrying`.
  """
  @type result :: :delivered | :discarded | :snoozed | :retrying

  @type channel :: :webhook | :slack | :telegram

  @typedoc """
  What happened to a channel: `:connected` (created or switched on),
  `:disabled` (switched off, by its owner or the system) or `:removed`
  (deleted).
  """
  @type change :: :connected | :disabled | :removed

  @typedoc "Why a channel was switched off; `:none` when its owner did it."
  @type disable_reason ::
          :none
          | :failure_limit
          | :token_revoked
          | :account_inactive
          | :channel_not_found
          | :webhook_url_revoked
          | :bot_blocked
          | :other

  # Mail sent by jobs that are not `Tymeslot.Workers.EmailWorker` actions,
  # each named after its worker.
  @standalone_actions ~w(send_configured_email send_refund_failed send_booking_payment_refunded
                         send_connect_account_restricted send_charge_dispute_opened
                         send_settling_payments_cut_off)

  @channels [:webhook, :slack, :telegram]
  @changes [:connected, :disabled, :removed]
  @disable_reasons [
    :none,
    :failure_limit,
    :token_revoked,
    :account_inactive,
    :channel_not_found,
    :webhook_url_revoked,
    :bot_blocked
  ]

  @doc """
  Runs `fun`, the body of the email job `job`, and emits
  `[:tymeslot, :email, :job]` with its outcome. `action` is the email's action
  name (an `Tymeslot.Notifications.EmailActions` name or one of the
  standalone workers'). Returns what `fun` returned; an exception is counted
  like any other failure (a retry, or a discard on the job's last attempt)
  and raised again.
  """
  @spec track_email_job(Oban.Job.t(), term(), (-> return)) :: return when return: term()
  def track_email_job(%Oban.Job{} = job, action, fun) when is_function(fun, 0) do
    tracked(job, [:tymeslot, :email, :job], %{action: email_action(action)}, & &1, fun)
  end

  @doc """
  Runs `fun`, the body of the delivery job `job` of `channel`, and emits
  `[:tymeslot, :automation, :delivery]` with its outcome. `event_type` is the
  wire name of the meeting event (`Tymeslot.Notifications.EventTypes`).
  Returns what `fun` returned.
  """
  @spec track_automation_delivery(Oban.Job.t(), channel(), term(), (-> return)) :: return
        when return: term()
  def track_automation_delivery(%Oban.Job{} = job, channel, event_type, fun)
      when channel in @channels and is_function(fun, 0) do
    tags = %{channel: channel, event_type: event_type(event_type)}

    # A snoozed delivery is simply one that will be tried again.
    tracked(job, [:tymeslot, :automation, :delivery], tags, &snoozed_is_retrying/1, fun)
  end

  @doc """
  Emits `[:tymeslot, :automation, :channel_changed]` for a channel that was
  `:connected` (created, switched back on), `:disabled` or `:removed`.
  `reason` says why it was disabled; `:none` is the owner's own doing, and
  `:other` any reason outside the known set.
  """
  @spec channel_changed(channel(), change(), atom()) :: :ok
  def channel_changed(channel, change, reason \\ :none)
      when channel in @channels and change in @changes do
    reason = if reason in @disable_reasons, do: reason, else: :other

    :telemetry.execute([:tymeslot, :automation, :channel_changed], %{count: 1}, %{
      channel: channel,
      change: change,
      reason: reason
    })
  end

  @doc """
  Reports the status a write left an integration of `channel` in: one that
  is sending (`:active`) has been connected, one that is `:paused` has been
  switched off by its owner, and any other status (waiting for its channel or
  chat, or disabled by the system) is neither.
  """
  @spec channel_status(channel(), atom()) :: :ok
  def channel_status(channel, :active), do: channel_changed(channel, :connected)
  def channel_status(channel, :paused), do: channel_changed(channel, :disabled)
  def channel_status(_channel, _status), do: :ok

  defp tracked(job, event, tags, normalise, fun) do
    result =
      try do
        fun.()
      catch
        kind, reason ->
          emit(event, tags, normalise.(outcome(:raised, job)))
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    emit(event, tags, normalise.(outcome(result, job)))
    result
  end

  defp emit(event, tags, result),
    do: :telemetry.execute(event, %{count: 1}, Map.put(tags, :result, result))

  defp snoozed_is_retrying(:snoozed), do: :retrying
  defp snoozed_is_retrying(result), do: result

  defp outcome(:ok, _job), do: :delivered
  defp outcome({:ok, _value}, _job), do: :delivered
  defp outcome({:discard, _reason}, _job), do: :discarded
  defp outcome({:cancel, _reason}, _job), do: :discarded
  defp outcome({:snooze, _seconds}, _job), do: :snoozed

  defp outcome(_failure, %Oban.Job{attempt: attempt, max_attempts: max}) when attempt >= max,
    do: :discarded

  defp outcome(_failure, _job), do: :retrying

  defp email_action(action) when is_binary(action) do
    if action in @standalone_actions or match?({:ok, _handler}, EmailActions.handler(action)),
      do: action,
      else: "other"
  end

  defp email_action(_action), do: "other"

  defp event_type(event_type) when is_binary(event_type) do
    if event_type in EventTypes.all(), do: event_type, else: "other"
  end

  defp event_type(_event_type), do: "other"
end
