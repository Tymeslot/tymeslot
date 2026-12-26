defmodule Tymeslot.Emails.EmailScheduler.IntegrationScheduler do
  @moduledoc "Schedules integration health and admin alert emails via Oban."

  alias Tymeslot.Clock
  alias Tymeslot.Emails.EmailScheduler.Helpers
  alias Tymeslot.Workers.EmailWorker

  # The reminder's copy, and the first email's, say "a week".
  @reauth_reminder_days 7

  # Two syncs, a quarter of an hour apart, and a margin for them to run.
  @unreadable_calendar_wait_seconds 35 * 60

  # Long enough for a reconnected integration's jobs to follow one another.
  @out_of_reach_wait_seconds 10 * 60

  @type entity_with_id :: %{required(:id) => pos_integer(), optional(atom()) => term()}

  @doc """
  Schedules an integration unhealthy notification email with medium priority.

  Uses a 30-day uniqueness window per user + integration + type so that a
  re-occurring flap does not immediately re-send after a cooldown expires.
  The ResponseHandler also honours the `notification_sent_at` the email worker
  stamps after delivery, for the same reason; the Oban uniqueness is a
  belt-and-suspenders safeguard.
  """
  @spec schedule_integration_unhealthy_notification(
          entity_with_id(),
          entity_with_id(),
          atom() | String.t()
        ) :: :ok | {:error, term()}
  def schedule_integration_unhealthy_notification(user, integration, type) do
    %{
      "action" => "send_integration_unhealthy_notification",
      "user_id" => user.id,
      "integration_id" => integration.id,
      "integration_type" => to_string(type)
    }
    |> EmailWorker.new(
      queue: :emails,
      priority: 2,
      unique: [
        # 30-day uniqueness to match the notification cooldown
        period: 30 * 24 * 60 * 60,
        fields: [:args, :queue],
        keys: [:action, :user_id, :integration_id, :integration_type]
      ]
    )
    |> Helpers.insert(user_id: user.id, integration_id: integration.id, type: type)
    |> Helpers.ok()
  end

  @doc """
  Schedules the email telling an owner that the system switched `integration`,
  one of their automation channels, off.

  Carries the time of the switch-off, by which its handler tells that the
  channel was switched on again in between. It has no uniqueness of its own:
  it is inserted in the transaction that switches the channel off, which only
  the first of several failures does.
  """
  @spec schedule_channel_switched_off(:webhook | :slack | :telegram, %{
          required(:id) => pos_integer(),
          required(:user_id) => pos_integer(),
          required(:disabled_at) => DateTime.t(),
          optional(atom()) => term()
        }) :: :ok | {:error, term()}
  def schedule_channel_switched_off(channel, integration) do
    %{
      "action" => "send_channel_switched_off",
      "user_id" => integration.user_id,
      "channel" => Atom.to_string(channel),
      "integration_id" => integration.id,
      "disabled_at" => DateTime.to_iso8601(integration.disabled_at)
    }
    |> EmailWorker.new(queue: :emails, priority: 2)
    |> Helpers.insert(
      user_id: integration.user_id,
      integration_id: integration.id,
      channel: channel
    )
    |> Helpers.ok()
  end

  @doc """
  Schedules a "reconnect required" notification email.

  Sent when an integration is flagged `needs_reauth`. The 30-day uniqueness
  window matches the unhealthy notification's: an integration that is flagged,
  reconnected and flagged again inside a month is a user already aware of the
  problem, and a second email would not tell them anything new.
  """
  @spec schedule_integration_reauth_notification(
          entity_with_id(),
          entity_with_id(),
          atom() | String.t()
        ) :: :ok | {:error, term()}
  def schedule_integration_reauth_notification(user, integration, type) do
    %{
      "action" => "send_integration_reauth_notification",
      "user_id" => user.id,
      "integration_id" => integration.id,
      "integration_type" => to_string(type)
    }
    |> EmailWorker.new(
      queue: :emails,
      priority: 2,
      unique: [
        period: 30 * 24 * 60 * 60,
        fields: [:args, :queue],
        keys: [:action, :user_id, :integration_id, :integration_type]
      ]
    )
    |> Helpers.insert(user_id: user.id, integration_id: integration.id, type: type)
    |> Helpers.ok()
  end

  @doc """
  Schedules the one reminder that `integration` still needs reconnecting, a
  week after it was flagged.

  Carries the time of the flag, `reauth_flagged_at`, by which its handler
  tells that the integration was reconnected in between, even if it has been
  flagged again since: that flag has a reminder of its own.

  One flag gets one reminder, however often this is called for it. A flag
  whose week is already over, or whose time was never recorded, gets none:
  its reminder would go out at once, long after the fact.
  """
  @spec schedule_integration_reauth_reminder(
          entity_with_id(),
          %{
            required(:id) => pos_integer(),
            required(:reauth_flagged_at) => DateTime.t() | nil,
            optional(atom()) => term()
          },
          atom() | String.t()
        ) :: :ok | {:error, term()}
  def schedule_integration_reauth_reminder(_user, %{reauth_flagged_at: nil}, _type), do: :ok

  def schedule_integration_reauth_reminder(user, integration, type) do
    due_at = DateTime.add(integration.reauth_flagged_at, @reauth_reminder_days, :day)

    if DateTime.after?(due_at, Clock.utc_now()),
      do: insert_reauth_reminder(user, integration, type, due_at),
      else: :ok
  end

  defp insert_reauth_reminder(user, integration, type, due_at) do
    %{
      "action" => "send_integration_reauth_reminder",
      "user_id" => user.id,
      "integration_id" => integration.id,
      "integration_type" => to_string(type),
      "flagged_at" => DateTime.to_iso8601(integration.reauth_flagged_at)
    }
    |> EmailWorker.new(
      queue: :emails,
      priority: 2,
      scheduled_at: due_at,
      unique: [
        period: 30 * 24 * 60 * 60,
        fields: [:args, :queue],
        keys: [:action, :user_id, :integration_id, :integration_type, :flagged_at]
      ]
    )
    |> Helpers.insert(user_id: user.id, integration_id: integration.id, type: type)
    |> Helpers.ok()
  end

  @doc """
  Schedules the email telling an owner that the calendar server no longer has
  `calendar_names`, so Tymeslot has stopped using them.

  Carries no uniqueness of its own: it is inserted in the transaction that
  deselects those calendars, which is the guarantee that one deselection
  sends one email (a retried sync finds them already deselected).
  """
  @spec schedule_calendars_removed_notification(pos_integer(), pos_integer(), [String.t()]) ::
          :ok | {:error, term()}
  def schedule_calendars_removed_notification(
        user_id,
        integration_id,
        [_first | _rest] = calendar_names
      ) do
    %{
      "action" => "send_calendars_removed_notification",
      "user_id" => user_id,
      "integration_id" => integration_id,
      "calendar_names" => calendar_names
    }
    |> EmailWorker.new(queue: :emails, priority: 2)
    |> Helpers.insert(
      user_id: user_id,
      integration_id: integration_id,
      count: length(calendar_names)
    )
    |> Helpers.ok()
  end

  @doc """
  Schedules the email telling an owner that their calendar server will not let
  Tymeslot read `calendar_id`, so their booking page offers no times.

  It waits for two more of the syncs that run every quarter of an hour, and
  the handler drops it when one of them ended the refusal. The caller asks for
  it at every sync until its owner has been told (`Calendar.ReadRefusal`); the
  day's uniqueness makes one email of that, and bounds a server that refuses
  and allows the same calendar by turns. A dropped job does not count, so the
  next refusal, or an integration switched on again, is told of at once.
  """
  @spec schedule_calendar_unreadable_notification(pos_integer(), pos_integer(), String.t()) ::
          :ok | {:error, term()}
  def schedule_calendar_unreadable_notification(user_id, integration_id, calendar_id) do
    %{
      "action" => "send_calendar_unreadable_notification",
      "user_id" => user_id,
      "integration_id" => integration_id,
      "calendar_id" => calendar_id
    }
    |> EmailWorker.new(
      queue: :emails,
      priority: 2,
      schedule_in: @unreadable_calendar_wait_seconds,
      unique: [
        period: 24 * 60 * 60,
        fields: [:args, :queue],
        keys: [:action, :integration_id, :calendar_id]
      ]
    )
    |> Helpers.insert([user_id: user_id, integration_id: integration_id], quiet_duplicates: true)
    |> Helpers.ok()
  end

  @doc """
  Schedules the email telling an owner that their video provider refuses to
  create rooms for an integration, with the refusal's `code`.

  Carries no uniqueness of its own: `Tymeslot.Integrations.Video.RoomCreationError`
  claims each code once per integration before calling this, inside the same
  transaction, which is the guarantee that the owner is emailed about it once.
  """
  @spec schedule_video_room_creation_error_notification(pos_integer(), pos_integer(), atom()) ::
          :ok | {:error, term()}
  def schedule_video_room_creation_error_notification(user_id, integration_id, code) do
    %{
      "action" => "send_video_room_creation_error_notification",
      "user_id" => user_id,
      "integration_id" => integration_id,
      "error_code" => Atom.to_string(code)
    }
    |> EmailWorker.new(queue: :emails, priority: 2)
    |> Helpers.insert(user_id: user_id, integration_id: integration_id, code: code)
    |> Helpers.ok()
  end

  @doc """
  Schedules the email asking a host to look at the video meetings of
  `provider` that were not found (`Tymeslot.Meetings.VideoRoomReplacement`).

  The email lists them as it is sent, #{div(@out_of_reach_wait_seconds, 60)} minutes
  after the last of them came up: an integration given another account has all
  its bookings' rooms looked for in one run, and the host gets one email about
  the lot.
  """
  @spec schedule_video_room_out_of_reach(pos_integer(), String.t()) :: :ok | {:error, term()}
  def schedule_video_room_out_of_reach(user_id, provider) do
    %{"action" => "send_video_room_out_of_reach", "user_id" => user_id, "provider" => provider}
    |> EmailWorker.new(
      queue: :emails,
      priority: 1,
      schedule_in: @out_of_reach_wait_seconds,
      replace: [scheduled: [:scheduled_at]],
      unique: [
        period: :infinity,
        fields: [:args, :queue],
        keys: [:action, :user_id, :provider],
        states: [:available, :scheduled, :retryable]
      ]
    )
    |> Helpers.insert(user_id: user_id, provider: provider)
    |> Helpers.ok()
  end

  @doc """
  Schedules an integration paused notification email.

  Sent once when the auto-pause worker pauses an integration. The
  90-day uniqueness window keeps a second notification from going out for
  the same integration within it, so one the user resumes and that is
  paused again inside 90 days is paused without an email.

  `days_unhealthy` is how many whole days the integration had been failing
  when it was paused, at least 1, for the email to state. It is stored as the
  job's `"cutoff_days"` argument, the name queued jobs carry.
  """
  @spec schedule_integration_paused_notification(
          entity_with_id(),
          entity_with_id(),
          atom() | String.t(),
          pos_integer()
        ) :: :ok | {:error, term()}
  def schedule_integration_paused_notification(user, integration, type, days_unhealthy) do
    %{
      "action" => "send_integration_paused_notification",
      "user_id" => user.id,
      "integration_id" => integration.id,
      "integration_type" => to_string(type),
      "cutoff_days" => days_unhealthy
    }
    |> EmailWorker.new(
      queue: :emails,
      priority: 2,
      unique: [
        period: 90 * 24 * 60 * 60,
        fields: [:args, :queue],
        keys: [:action, :user_id, :integration_id, :integration_type]
      ]
    )
    |> Helpers.insert(user_id: user.id, integration_id: integration.id, type: type)
    |> Helpers.ok()
  end

  @doc """
  Schedules an administrative alert email.

  Delegates to `Tymeslot.Workers.EmailWorker.AdminAlertScheduler.schedule/6`,
  which handles dedup via Oban's uniqueness constraint (24-hour window keyed on
  recipient + category + dedup hash; pass `dedup_key:` in `opts` to override
  the default message-based hash).
  """
  @spec schedule_admin_alert(
          recipient :: String.t(),
          category :: String.t(),
          severity :: :info | :warning | :error,
          message :: String.t(),
          metadata :: map(),
          opts :: [dedup_key: String.t()]
        ) :: :ok | {:error, term()}
  defdelegate schedule_admin_alert(recipient, category, severity, message, metadata, opts \\ []),
    to: Tymeslot.Workers.EmailWorker.AdminAlertScheduler,
    as: :schedule

  @doc """
  Schedules the daily digest email of info-severity admin alerts.

  Delegates to `Tymeslot.Workers.EmailWorker.AdminAlertScheduler.schedule_digest/2`.
  """
  @spec schedule_admin_alert_digest(recipient :: String.t(), digest :: map()) ::
          :ok | {:error, term()}
  defdelegate schedule_admin_alert_digest(recipient, digest),
    to: Tymeslot.Workers.EmailWorker.AdminAlertScheduler,
    as: :schedule_digest
end
