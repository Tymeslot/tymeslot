defmodule Tymeslot.Emails.Templates.IntegrationPaused do
  @moduledoc """
  Email telling a user that an integration has been automatically paused, and
  how many days it had been failing by then, in the user's own language.

  For a calendar the availability check counts on, it also says what the pause
  does to their booking page: that no times are offered, or that only the
  events known so far block (`SystemPause.effect/1`).
  """

  use Gettext, backend: TymeslotWeb.Gettext
  # Mailed to the host, in the host's own language.
  use TymeslotWeb.Gettext.Audience, :host

  alias Swoosh.Email
  alias Tymeslot.Emails.RecipientLocale
  alias Tymeslot.Emails.Shared.{IntegrationLabels, IntegrationNotice}
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.SystemPause

  @doc "The email, addressed and rendered in the recipient's locale."
  @spec render(
          Tymeslot.Emails.EmailService.user_map(),
          IntegrationLabels.integration(),
          IntegrationLabels.kind(),
          pos_integer()
        ) :: Email.t()
  def render(user, integration, kind, days_unhealthy) do
    RecipientLocale.with_user_locale(user, fn ->
      IntegrationNotice.email(user, copy(integration, kind, days_unhealthy))
    end)
  end

  defp copy(integration, kind, days) do
    name = IntegrationLabels.integration_name(integration, kind)
    effect = if kind == :calendar, do: SystemPause.effect(integration), else: :none

    %{
      subject: subject(kind),
      title: dgettext("emails_integrations", "Integration paused"),
      preheader:
        dgettext("emails_integrations", "Your %{integration} integration has been paused",
          integration: name
        ),
      subtitle:
        dngettext(
          "emails_integrations",
          "Your %{integration} integration has been paused after %{count} day of failed health checks.",
          "Your %{integration} integration has been paused after %{count} days of failed health checks.",
          days,
          integration: name
        ),
      eyebrow: dgettext("emails_integrations", "Integration"),
      reason:
        dngettext(
          "emails_integrations",
          "We've paused your %{integration} integration after %{count} day of failed health checks. Reconnect when you're ready and it'll resume.",
          "We've paused your %{integration} integration after %{count} days of failed health checks. Reconnect when you're ready and it'll resume.",
          days,
          integration: name
        ),
      happening_heading: dgettext("emails_integrations", "What's happening?"),
      happening: {happening(effect, name, days), name},
      next_heading: dgettext("emails_integrations", "How do I bring it back?"),
      next: [
        dgettext("emails_integrations", "Open your integration settings"),
        resume_step(integration),
        dgettext(
          "emails_integrations",
          "If you no longer need this integration, you can simply remove it"
        )
      ],
      button: dgettext("emails_integrations", "Open Integration Settings"),
      settings_url: IntegrationLabels.settings_url(kind),
      footer:
        dgettext(
          "emails_integrations",
          "This is the only paused-integration notification you'll receive for this integration. Reactivating it will reset the health monitor."
        )
    }
  end

  defp happening(:closes_booking_page, name, _days),
    do:
      dgettext(
        "emails_integrations",
        "Tymeslot has not been able to read your %{integration} integration, so it has stopped trying. Your booking page offers no times until you reconnect it, because Tymeslot will not offer a time it cannot check against this calendar. If you have another calendar connected, you can switch this one off or remove it instead. Nothing has been deleted, and your existing bookings are not affected.",
        integration: name
      )

  defp happening(:keeps_known_events, name, _days),
    do:
      dgettext(
        "emails_integrations",
        "Tymeslot has not been able to read your %{integration} integration, so it has stopped trying. Your booking page stays open, but only the events Tymeslot already knew from this calendar block times. Anything added to it since is not seen, and new bookings are not added to it. Nothing has been deleted, and your existing bookings are not affected.",
        integration: name
      )

  defp happening(:none, name, days),
    do:
      dngettext(
        "emails_integrations",
        "Your %{integration} integration has been failing connection checks for at least %{count} day. We've paused it so it stops consuming resources and stops generating noise. Nothing has been deleted: your settings, calendar selections, and history are all preserved.",
        "Your %{integration} integration has been failing connection checks for at least %{count} days. We've paused it so it stops consuming resources and stops generating noise. Nothing has been deleted: your settings, calendar selections, and history are all preserved.",
        days,
        integration: name
      )

  # A calendar the system paused still shows as switched on, so it is resumed
  # by switching it off and on; a subscription has no Reconnect button, and a
  # dead link is replaced by subscribing again.
  defp resume_step(integration) do
    cond do
      not SystemPause.paused?(integration) -> reconnect_step()
      ProviderConfig.subscription?(integration.provider) -> resubscribe_step()
      true -> reconnect_calendar_step()
    end
  end

  defp resubscribe_step,
    do:
      dgettext(
        "emails_integrations",
        "If the calendar's link works again, switch the integration off and on again. Otherwise delete it and subscribe with a new link"
      )

  defp reconnect_calendar_step do
    action = dgettext("emails_integrations", "Reconnect")

    {dgettext(
       "emails_integrations",
       "Click %{action} and supply fresh credentials, or switch the integration off and on again if the underlying issue is already fixed",
       action: action
     ), action}
  end

  defp reconnect_step do
    action = dgettext("emails_integrations", "Reconnect")

    {dgettext(
       "emails_integrations",
       "Click %{action} and supply fresh credentials, or toggle the integration back on if the underlying issue is already fixed",
       action: action
     ), action}
  end

  defp subject(:video),
    do: dgettext("emails_integrations", "Your video integration has been paused")

  defp subject(_kind),
    do: dgettext("emails_integrations", "Your calendar integration has been paused")
end
