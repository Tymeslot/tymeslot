defmodule Tymeslot.Emails.Templates.VideoRoomOutOfReach do
  @moduledoc """
  The email asking a host to look at the video meetings of one or more
  bookings, which were not found on the account connected for the provider.
  They may be on another account or calendar, still at an old time, or
  deleted, and only the host can tell which.

  Scheduled by `Tymeslot.Meetings.VideoRoomReplacement`. Rendered in the
  host's locale.
  """

  use Gettext, backend: TymeslotWeb.Gettext
  # Mailed to the host, in the host's own language.
  use TymeslotWeb.Gettext.Audience, :host

  alias Swoosh.Email
  alias Tymeslot.Emails.EmailService
  alias Tymeslot.Emails.HostClock
  alias Tymeslot.Emails.RecipientLocale
  alias Tymeslot.Emails.Shared.{Formatting, IntegrationLabels, IntegrationNotice}
  alias Tymeslot.Meetings.MeetingLinks
  alias Tymeslot.Utils.DateTimeUtils
  alias Tymeslot.Utils.UrlBuilder

  # More would make a list nobody reads; the rest are counted.
  @listed 20

  @doc "The email to `user` about `meetings`, soonest first, in their locale."
  @spec render(EmailService.user_map(), String.t(), [map(), ...]) :: Email.t()
  def render(user, provider, [_first | _rest] = meetings) do
    RecipientLocale.with_user_locale(user, fn ->
      provider = IntegrationLabels.provider_name(%{provider: provider}, :video)
      IntegrationNotice.email(user, copy(provider, meetings))
    end)
  end

  defp copy(provider, meetings) do
    count = length(meetings)
    subject = subject(meetings)

    %{
      subject: subject,
      title:
        dngettext(
          "emails_integrations",
          "A video meeting to check",
          "%{count} video meetings to check",
          count
        ),
      preheader: subject,
      subtitle: subject,
      eyebrow: dgettext("emails_integrations", "Action required"),
      reason: reason(provider, meetings),
      reason_items: listed(meetings),
      happening_heading: dgettext("emails_integrations", "What's happening?"),
      happening:
        dgettext(
          "emails_integrations",
          "If a meeting is on another account or calendar, its link still works but the meeting may show an old time. If it was deleted, the link your attendees have no longer works. Tymeslot cannot tell which, and has not written to them about it."
        ),
      next_heading: dgettext("emails_integrations", "What should I do?"),
      next: [
        dngettext(
          "emails_integrations",
          "Open the booking and try its video link.",
          "Open each booking and try its video link.",
          count
        ),
        dgettext(
          "emails_integrations",
          "If the link works, check in %{provider} that the meeting is at the time of the booking.",
          provider: provider
        ),
        dgettext(
          "emails_integrations",
          "If it does not, send your attendees another link yourself."
        )
      ],
      button: button(meetings),
      settings_url: url(meetings),
      footer:
        dngettext(
          "emails_integrations",
          "The booking itself is up to date in Tymeslot. Only its video meeting needs a look.",
          "The bookings themselves are up to date in Tymeslot. Only their video meetings need a look.",
          count
        )
    }
  end

  defp subject([meeting]) do
    dgettext("emails_integrations", "Check the video link of \"%{title}\" (%{date})",
      title: title(meeting),
      date: date(meeting)
    )
  end

  defp subject(meetings) do
    dngettext(
      "emails_integrations",
      "Check the video link of %{count} booking",
      "Check the video links of %{count} bookings",
      length(meetings)
    )
  end

  defp reason(provider, [meeting]) do
    dgettext(
      "emails_integrations",
      "Tymeslot did not find the video meeting of the booking \"%{title}\" on the %{provider} account you have connected, so it cannot keep the meeting up to date.",
      title: title(meeting),
      provider: provider
    )
  end

  defp reason(provider, _meetings) do
    dgettext(
      "emails_integrations",
      "Tymeslot did not find the video meetings of these bookings on the %{provider} account you have connected, so it cannot keep the meetings up to date:",
      provider: provider
    )
  end

  # One booking is named in the reason itself; several are listed under it.
  defp listed([_meeting]), do: []

  defp listed(meetings) do
    {listed, rest} = Enum.split(meetings, @listed)
    Enum.map(listed, &"#{title(&1)} (#{date(&1)})") ++ unlisted(length(rest))
  end

  defp unlisted(0), do: []

  defp unlisted(count),
    do: [
      dngettext("emails_integrations", "%{count} more booking", "%{count} more bookings", count)
    ]

  defp button([_meeting]), do: dgettext("emails_host", "View Meeting Details")
  defp button(_meetings), do: dgettext("emails_integrations", "Open your bookings")

  defp url([meeting]), do: MeetingLinks.host_view_url(meeting.id)
  defp url(_meetings), do: UrlBuilder.dashboard_url(:meetings)

  defp title(meeting), do: meeting.title || dgettext("emails_host", "Meeting")

  defp date(meeting) do
    locale = Gettext.get_locale(TymeslotWeb.Gettext)
    clock = HostClock.for_meeting(meeting, locale)

    meeting.start_time
    |> DateTimeUtils.convert_to_timezone(clock.timezone)
    |> Formatting.format_date_short(locale)
  end
end
