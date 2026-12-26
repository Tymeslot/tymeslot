defmodule Tymeslot.Emails.EmailService.IntegrationEmails do
  @moduledoc """
  Delivers the integration emails and the admin alerts. Each template builds
  its whole email, recipient and subject included, in the recipient's locale;
  this module only logs and delivers.
  """

  require Logger

  alias Tymeslot.Emails.Delivery

  alias Tymeslot.Emails.Templates.{
    AdminAlert,
    AdminAlertDigest,
    CalendarsRemoved,
    CalendarUnreadable,
    ChannelSwitchedOff,
    IntegrationPaused,
    IntegrationReauthRequired,
    IntegrationUnhealthy,
    VideoRoomCreationError,
    VideoRoomOutOfReach
  }

  @doc """
  Sends an integration unhealthy notification to the integration owner.
  Called when an integration has been failing health checks for over 48 hours.
  """
  @spec send_integration_unhealthy_notification(
          Tymeslot.Emails.EmailService.user_map(),
          %{required(:provider) => atom(), optional(atom()) => term()},
          atom() | String.t()
        ) ::
          {:ok, any()} | {:error, any()}
  def send_integration_unhealthy_notification(user, integration, type) do
    Logger.info("Sending integration unhealthy notification",
      user_id: user.id,
      integration_id: integration.id,
      type: type
    )

    user
    |> IntegrationUnhealthy.render(integration, type)
    |> Delivery.deliver()
  end

  @doc """
  Tells an owner that the system switched their webhook, Slack or Telegram
  connection `name` off, and why.
  """
  @spec send_channel_switched_off(
          Tymeslot.Emails.EmailService.user_map(),
          ChannelSwitchedOff.channel(),
          String.t(),
          atom()
        ) :: {:ok, any()} | {:error, any()}
  def send_channel_switched_off(user, channel, name, reason) do
    Logger.info("Sending channel switched off notice", user_id: user.id, channel: channel)

    user
    |> ChannelSwitchedOff.render(channel, name, reason)
    |> Delivery.deliver()
  end

  @doc """
  Sends a "reconnect required" notification to the integration owner.

  Called when an integration is flagged `needs_reauth` — a revoked grant, or
  one whose scopes no longer cover what Tymeslot must do. Unlike the unhealthy
  notification, this one describes a state that cannot resolve itself.
  """
  @spec send_integration_reauth_notification(
          Tymeslot.Emails.EmailService.user_map(),
          %{required(:provider) => atom(), optional(atom()) => term()},
          atom() | String.t()
        ) ::
          {:ok, any()} | {:error, any()}
  def send_integration_reauth_notification(user, integration, type) do
    Logger.info("Sending integration reauth notification",
      user_id: user.id,
      integration_id: integration.id,
      type: type
    )

    user
    |> IntegrationReauthRequired.render(integration, type)
    |> Delivery.deliver()
  end

  @doc """
  Sends the reminder that follows `send_integration_reauth_notification/3`
  when the integration has not been reconnected.
  """
  @spec send_integration_reauth_reminder(
          Tymeslot.Emails.EmailService.user_map(),
          %{required(:provider) => atom(), optional(atom()) => term()},
          atom() | String.t()
        ) ::
          {:ok, any()} | {:error, any()}
  def send_integration_reauth_reminder(user, integration, type) do
    Logger.info("Sending integration reauth reminder",
      user_id: user.id,
      integration_id: integration.id,
      type: type
    )

    user
    |> IntegrationReauthRequired.render_reminder(integration, type)
    |> Delivery.deliver()
  end

  @doc """
  Sends an integration paused notification to the integration owner.
  `days_unhealthy` is how many whole days it had been failing when it was
  paused, which the email states.
  """
  @spec send_integration_paused_notification(
          Tymeslot.Emails.EmailService.user_map(),
          %{required(:provider) => atom(), optional(atom()) => term()},
          atom() | String.t(),
          pos_integer()
        ) ::
          {:ok, any()} | {:error, any()}
  def send_integration_paused_notification(user, integration, type, days_unhealthy) do
    Logger.info("Sending integration paused notification",
      user_id: user.id,
      integration_id: integration.id,
      type: type
    )

    user
    |> IntegrationPaused.render(integration, type, days_unhealthy)
    |> Delivery.deliver()
  end

  @doc """
  Tells the owner of a video integration that its provider refuses to create
  rooms for it, why, and how to fix it, from the refusal recorded on
  `integration`.

  """
  @spec send_video_room_creation_error_notification(
          Tymeslot.Emails.EmailService.user_map(),
          map()
        ) :: {:ok, any()} | {:error, any()}
  def send_video_room_creation_error_notification(user, integration) do
    Logger.info("Sending video room creation error notification",
      user_id: user.id,
      integration_id: integration.id,
      code: integration.room_creation_error
    )

    user
    |> VideoRoomCreationError.render(integration)
    |> Delivery.deliver()
  end

  @doc """
  Asks the host `user` to look at the video meetings of `meetings`, which
  were not found on the `provider` account they have connected.
  """
  @spec send_video_room_out_of_reach(
          Tymeslot.Emails.EmailService.user_map(),
          String.t(),
          [map(), ...]
        ) :: {:ok, any()} | {:error, any()}
  def send_video_room_out_of_reach(user, provider, meetings) do
    Logger.info("Sending video room out of reach notification",
      user_id: user.id,
      provider: provider,
      count: length(meetings)
    )

    user
    |> VideoRoomOutOfReach.render(provider, meetings)
    |> Delivery.deliver()
  end

  @doc """
  Tells the owner of a calendar integration that the calendar server no
  longer has `calendar_names`, so Tymeslot has stopped using them.
  """
  @spec send_calendars_removed_notification(
          Tymeslot.Emails.EmailService.user_map(),
          map(),
          [String.t()]
        ) :: {:ok, any()} | {:error, any()}
  def send_calendars_removed_notification(user, integration, calendar_names) do
    Logger.info("Sending calendars removed notification",
      user_id: user.id,
      integration_id: integration.id,
      count: length(calendar_names)
    )

    user
    |> CalendarsRemoved.render(integration, calendar_names)
    |> Delivery.deliver()
  end

  @doc """
  Tells the owner of a calendar integration that its server will not let
  Tymeslot read `calendar`, so their booking page offers no times.
  """
  @spec send_calendar_unreadable_notification(
          Tymeslot.Emails.EmailService.user_map(),
          map(),
          Tymeslot.Emails.EmailService.unreadable_calendar()
        ) :: {:ok, any()} | {:error, any()}
  def send_calendar_unreadable_notification(user, integration, calendar) do
    Logger.info("Sending unreadable calendar notification",
      user_id: user.id,
      integration_id: integration.id
    )

    user
    |> CalendarUnreadable.render(integration, calendar)
    |> Delivery.deliver()
  end

  @doc """
  Delivers an administrative alert email to the configured admin recipient.

  Used by `Tymeslot.AdminAlertDelivery.EmailNotifier` to send alerts
  generated by `Tymeslot.Infrastructure.AdminAlerts.send_alert/2`.
  """
  @spec send_admin_alert(String.t(), String.t(), :info | :warning | :error, String.t(), map()) ::
          {:ok, any()} | {:error, any()}
  def send_admin_alert(recipient, category, severity, message, metadata) do
    Logger.info("Sending admin alert email",
      category: category,
      severity: severity
    )

    recipient
    |> AdminAlert.render(category, severity, message, metadata)
    |> Delivery.deliver()
  end

  @doc """
  Delivers the daily digest of info-severity admin alerts to the configured
  admin recipient.

  `digest` is the job's payload as `Tymeslot.Workers.EmailWorker` stores it:
  string keys, with `"entries"`, `"omitted"` and `"deployment"`. See
  `Tymeslot.AdminAlertDelivery.Digest`.
  """
  @spec send_admin_alert_digest(String.t(), map()) :: {:ok, any()} | {:error, any()}
  def send_admin_alert_digest(recipient, digest) do
    Logger.info("Sending admin alert digest email",
      entries: length(Map.get(digest, "entries", []))
    )

    recipient
    |> AdminAlertDigest.render(digest)
    |> Delivery.deliver()
  end
end
