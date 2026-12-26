defmodule Tymeslot.Emails.Templates.CalendarUnreadable do
  @moduledoc """
  MJML email template telling the owner of a calendar integration that its
  server will not let Tymeslot read a calendar that blocks times, so their
  booking page offers none, and what ends that.

  One email per refusal (`Tymeslot.Integrations.Calendar.ReadRefusal`); the
  integration's card says the same until the calendar is read again or stops
  blocking.

  Rendered in the owner's locale.
  """

  use Gettext, backend: TymeslotWeb.Gettext
  # Mailed to the host, in the host's own language.
  use TymeslotWeb.Gettext.Audience, :host

  alias Swoosh.Email
  alias Tymeslot.Emails.RecipientLocale
  alias Tymeslot.Emails.Shared.{IntegrationLabels, IntegrationNotice}

  @doc """
  The email about `calendar`, addressed and rendered in the recipient's locale.
  When it `takes_bookings?`, it can be set not to block only once they go
  elsewhere, which the email then says too.
  """
  @spec render(
          Tymeslot.Emails.EmailService.user_map(),
          %{required(:name) => String.t(), optional(atom()) => term()},
          Tymeslot.Emails.EmailService.unreadable_calendar()
        ) :: Email.t()
  def render(user, integration, calendar) do
    RecipientLocale.with_user_locale(user, fn ->
      IntegrationNotice.email(user, copy(integration, calendar))
    end)
  end

  defp copy(integration, calendar) do
    subject =
      dgettext(
        "emails_integrations",
        "Your booking page offers no times: “%{calendar}” cannot be read",
        calendar: calendar.name
      )

    %{
      subject: subject,
      preheader: subject,
      subtitle: subject,
      eyebrow: dgettext("emails_integrations", "Integration"),
      title: dgettext("emails_integrations", "Your booking page offers no times"),
      reason:
        dgettext(
          "emails_integrations",
          "The calendar server behind %{integration} refuses Tymeslot access to the calendar “%{calendar}”.",
          integration: integration.name,
          calendar: calendar.name
        ),
      happening_heading: dgettext("emails_integrations", "What's happening?"),
      happening:
        dgettext(
          "emails_integrations",
          "This calendar blocks times on your booking page. While Tymeslot cannot read it, it cannot tell when you are busy, so it offers no times rather than risk a double booking. This usually means that the calendar is no longer shared with you."
        ),
      next_heading: dgettext("emails_integrations", "What should I do?"),
      next: next(calendar),
      button: dgettext("emails_integrations", "Open calendar settings"),
      settings_url: IntegrationLabels.settings_url(:calendar),
      footer:
        dgettext(
          "emails_integrations",
          "You get this email once each time access to a calendar is refused. The notice in your calendar settings stays until it is resolved."
        )
    }
  end

  defp next(%{takes_bookings?: false}) do
    dgettext(
      "emails_integrations",
      "Ask the calendar's owner to share it with you again. To offer times without it, set it to “Show only” or “Off” in your calendar settings; its events then no longer block any times."
    )
  end

  defp next(%{takes_bookings?: true, name: name} = calendar) do
    move_bookings =
      dgettext(
        "emails_integrations",
        "Bookings go into “%{calendar}”. Before you can set it to “Show only” or “Off”, choose another calendar for them.",
        calendar: name
      )

    next(%{calendar | takes_bookings?: false}) <> " " <> move_bookings
  end
end
