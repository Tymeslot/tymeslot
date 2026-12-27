defmodule Tymeslot.Notifications.ChannelFanout do
  @moduledoc """
  Fans one booking event out to every notification channel (webhooks,
  Telegram, Slack).

  The organiser, the event's wire name and the organiser's access to
  automations are resolved once per event here, rather than once per
  channel. Each channel's deliveries are scheduled in a transaction of their
  own: one that raises, or cannot schedule every delivery, is reported and
  schedules none, the remaining channels still run, and the caller, a job
  (`Tymeslot.Workers.ChannelFanoutWorker`,
  `Tymeslot.Workers.SeriesAutomationWorker`), is told to retry.
  """

  require Logger

  alias Tymeslot.BookingSeries.Automation
  alias Tymeslot.Clock
  alias Tymeslot.Features
  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Jobs.DeliveryClaims
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Notifications.EventTypes
  alias Tymeslot.Notifications.Relevance
  alias Tymeslot.Repo
  alias Tymeslot.Slack
  alias Tymeslot.Telegram
  alias Tymeslot.Webhooks

  @channels [webhooks: Webhooks, telegram: Telegram, slack: Slack]

  # The channels a person reads, dropped once the event no longer matters
  # (`Tymeslot.Notifications.Relevance`). Webhooks always go: they keep an
  # integration in step with the meeting's state.
  @read_by_people [:telegram, :slack]

  @typedoc "Why an event reached no channel, or not every channel."
  @type error ::
          :no_organizer
          | :not_a_meeting
          | {:channels_failed, [atom()]}
          | term()

  @doc """
  Schedules `event` (an internal event atom or its wire name) about
  `meeting` on every channel the organiser has subscribed to it.

  Options:

    * `:channels` — the `{name, context}` pairs to fan out to, each context
      implementing `Tymeslot.Notifications.Channel`. Defaults to webhooks,
      Telegram and Slack, in that order.
    * `:series` — the `series` object a series event carries
      (`Tymeslot.BookingSeries.Automation`). Without it, the event carries
      the meeting's place in its series, or nil for a booking outside one.
    * `:acted_by` — who cancelled or moved the meeting
      (`Tymeslot.Notifications.Actor`), for the messages that say so.
    * `:relevant_until` — when Telegram and Slack stop being told: past it,
      only webhooks are scheduled. Defaults to
      `Tymeslot.Notifications.Relevance.channel_event/2` for the event, which
      each message is held to again as it is sent.
    * `:job_id` — the job announcing the event. Each channel is claimed for
      it (`Tymeslot.Jobs.DeliveryClaims`) with the deliveries it schedules, so
      another run of the job skips the channels already told.

  `{:error, {:channels_failed, channels}}` names the channels that scheduled
  nothing.
  """
  @spec dispatch(atom() | String.t(), MeetingSchema.t() | term(), keyword()) ::
          :ok | {:error, error()}
  def dispatch(event, meeting, opts \\ [])

  def dispatch(event, %MeetingSchema{organizer_user_id: nil} = meeting, _opts) do
    Logger.warning("Cannot dispatch channel notifications: meeting has no organizer_user_id",
      meeting_id: meeting.id,
      event: event
    )

    {:error, :no_organizer}
  end

  def dispatch(event, %MeetingSchema{organizer_user_id: user_id} = meeting, opts) do
    with {:ok, event_type} <- wire_name(event, meeting),
         :ok <- check_access(user_id, event_type) do
      series = Keyword.get_lazy(opts, :series, fn -> series_place(meeting, event_type) end)

      relevant_until =
        Keyword.get_lazy(opts, :relevant_until, fn ->
          Relevance.channel_event(event_type, meeting)
        end)

      opts
      |> Keyword.get(:channels, @channels)
      |> still_owed(relevant_until, event_type, meeting)
      |> Enum.reject(fn {channel, context} ->
        dispatch_channel(
          {channel, context},
          user_id,
          event_type,
          {meeting, series, opts[:acted_by]},
          opts[:job_id]
        ) == :ok
      end)
      |> outcome()
    end
  end

  # The `Events` entry points take any term; something other than a meeting
  # row reaching the fan-out is reported, not raised into the caller.
  def dispatch(event, _meeting, _opts) do
    Logger.error("Cannot dispatch channel notifications for a non-meeting", event: event)
    {:error, :not_a_meeting}
  end

  @doc """
  What a job that ran `dispatch/3` returns: an error only where another run
  can help. A host whose plan has no automations is owed nothing.
  """
  @spec retryable_only(:ok | {:error, error()}) ::
          :ok | {:error, :feature_access_checker_failed | {:channels_failed, [atom()]}}
  def retryable_only({:error, :feature_access_checker_failed} = error), do: error
  def retryable_only({:error, {:channels_failed, _channels}} = error), do: error
  def retryable_only(_settled), do: :ok

  defp outcome([]), do: :ok
  defp outcome(failed), do: {:error, {:channels_failed, Keyword.keys(failed)}}

  defp still_owed(channels, relevant_until, event_type, meeting) do
    if Relevance.relevant?(relevant_until, Clock.utc_now()) do
      channels
    else
      Logger.info("Chat notifications no longer relevant, not sent",
        event_type: event_type,
        meeting_id: meeting.id,
        relevant_until: relevant_until
      )

      Enum.reject(channels, fn {channel, _context} -> channel in @read_by_people end)
    end
  end

  # An unknown internal atom raises in `EventTypes`; that is a programming
  # error, reported rather than allowed to abort the caller's fan-out.
  defp wire_name(event, _meeting) when is_binary(event), do: {:ok, event}

  defp wire_name(event, meeting) when is_atom(event) do
    {:ok, EventTypes.to_event_type(event)}
  rescue
    exception ->
      ErrorTracking.report_error(exception, __STACKTRACE__, %{
        channel: :all,
        event: event,
        meeting_id: meeting.id
      })

      {:error, {:dispatch_failed, exception}}
  end

  defp check_access(user_id, event_type) do
    case Features.check_access(user_id, :automations_allowed) do
      :ok ->
        :ok

      {:error, :feature_access_checker_failed} = error ->
        Logger.warning("Feature access check failed, channel notifications not scheduled",
          user_id: user_id,
          event_type: event_type
        )

        error

      {:error, reason} = error ->
        Logger.debug("Skipping channel notifications without automations access",
          user_id: user_id,
          event_type: event_type,
          reason: reason
        )

        error
    end
  end

  # Reading the series is as best-effort as the channels: an event that
  # cannot say where its session sits in a series still goes out.
  defp series_place(meeting, event_type) do
    Automation.place(meeting)
  rescue
    exception ->
      ErrorTracking.report_error(exception, __STACKTRACE__, %{
        channel: :all,
        event: event_type,
        meeting_id: meeting.id
      })

      nil
  end

  # The claim and the deliveries commit together, so no run of the job leaves
  # a channel half told, or tells one twice.
  defp dispatch_channel(
         {channel, context},
         user_id,
         event_type,
         {meeting, series, acted_by},
         job_id
       ) do
    result =
      Repo.transaction(fn ->
        with :claimed <- claim(job_id, channel) do
          outcomes = context.schedule_for_event(user_id, event_type, meeting, series, acted_by)
          Enum.each(outcomes, &log_outcome(&1, channel, event_type))

          if Enum.any?(outcomes, &match?({_id, {:error, _reason}}, &1)),
            do: Repo.rollback(:not_scheduled)
        end
      end)

    with {:ok, _scheduled} <- result, do: :ok
  rescue
    exception ->
      ErrorTracking.report_error(exception, __STACKTRACE__, %{
        channel: channel,
        event: event_type,
        meeting_id: meeting.id
      })

      {:error, exception}
  end

  defp claim(nil, _channel), do: :claimed
  defp claim(job_id, channel), do: DeliveryClaims.claim(job_id, "channel:#{channel}")

  defp log_outcome({_id, :ok}, _channel, _event_type), do: :ok

  defp log_outcome({id, {:error, reason}}, channel, event_type) do
    Logger.warning("Failed to schedule channel delivery",
      channel: channel,
      integration_id: id,
      event_type: event_type,
      reason: LogFormat.reason(reason)
    )
  end
end
