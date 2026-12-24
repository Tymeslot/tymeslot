defmodule Tymeslot.Emails.Templates.VideoRoomOutOfReach do
  @moduledoc """
  The email asking a booking's host to look at its video meeting. The booking
  moved, and the account now connected for the provider does not hold the
  meeting, which was made before the integration was disconnected. It may be
  on another account, still at the old time, or deleted, and only the host
  can tell which.

  Scheduled by `Tymeslot.Meetings.VideoRoomReplacement`. Rendered in the
  host's locale.
  """

  use Gettext, backend: TymeslotWeb.Gettext
  # Mailed to the host, in the host's own language.
  use TymeslotWeb.Gettext.Audience, :host

  alias Swoosh.Email
  alias Tymeslot.Emails.HostClock
  alias Tymeslot.Emails.RecipientLocale
  alias Tymeslot.Emails.Shared.{Formatting, IntegrationLabels, IntegrationNotice}
  alias Tymeslot.Emails.Templates.CalendarSyncError
  alias Tymeslot.Meetings.MeetingLinks
  alias Tymeslot.Utils.DateTimeUtils

  @doc "The email to `meeting`'s organiser, in their locale."
  @spec render(map()) :: Email.t()
  def render(meeting) do
    RecipientLocale.with_user_id_locale(meeting.organizer_user_id, fn ->
      {name, email} = CalendarSyncError.recipient(meeting)
      IntegrationNotice.email(%{name: name, email: email}, copy(meeting))
    end)
  end

  defp copy(meeting) do
    title = meeting.title || dgettext("emails_host", "Meeting")
    provider = IntegrationLabels.provider_name(%{provider: meeting.video_provider}, :video)

    subject =
      dgettext("emails_integrations", "Check the video link of \"%{title}\" (%{date})",
        title: title,
        date: date(meeting)
      )

    %{
      subject: subject,
      title: dgettext("emails_integrations", "A video meeting to check"),
      preheader: subject,
      subtitle: subject,
      eyebrow: dgettext("emails_integrations", "Action required"),
      reason:
        dgettext(
          "emails_integrations",
          "The booking \"%{title}\" moved to a new time, but its video meeting is not on the %{provider} account you have connected now, so Tymeslot could not move it.",
          title: title,
          provider: provider
        ),
      happening_heading: dgettext("emails_integrations", "What's happening?"),
      happening:
        dgettext(
          "emails_integrations",
          "The video meeting was made before you disconnected %{provider}. If it is on another account, its link still works but the meeting may show the old time. If it was deleted, the link your attendees have no longer works. Tymeslot cannot tell which, and has not written to them about it.",
          provider: provider
        ),
      next_heading: dgettext("emails_integrations", "What should I do?"),
      next: [
        dgettext("emails_integrations", "Open the booking and try its video link."),
        dgettext(
          "emails_integrations",
          "If the link works, set the meeting to the new time in %{provider}.",
          provider: provider
        ),
        dgettext(
          "emails_integrations",
          "If it does not, send your attendees another link yourself."
        )
      ],
      button: dgettext("emails_host", "View Meeting Details"),
      settings_url: MeetingLinks.host_view_url(meeting.id),
      footer:
        dgettext(
          "emails_integrations",
          "The booking itself is up to date in Tymeslot. Only its video meeting needs a look."
        )
    }
  end

  defp date(meeting) do
    locale = Gettext.get_locale(TymeslotWeb.Gettext)
    clock = HostClock.for_meeting(meeting, locale)

    meeting.start_time
    |> DateTimeUtils.convert_to_timezone(clock.timezone)
    |> Formatting.format_date_short(locale)
  end
end
