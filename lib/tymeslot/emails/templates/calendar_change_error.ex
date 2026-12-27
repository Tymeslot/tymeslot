defmodule Tymeslot.Emails.Templates.CalendarChangeError do
  @moduledoc """
  The email telling a booking's host that the event in their calendar is out of
  step with it and has to be put right by hand: `:update` for a booking that
  moved or changed, `:delete` for one that no longer takes place, `:replaced`
  for one that has a new event while its old one is still there.

  The event itself was not read, so the copy says what may be there. A booking
  whose event could not be added in the first place has its own email
  (`Tymeslot.Emails.Templates.CalendarSyncError`), which words the failures
  shared by both. Addressed and rendered as that one is.
  """

  alias Swoosh.Email
  alias Tymeslot.Emails.HostClock
  alias Tymeslot.Emails.RecipientLocale

  alias Tymeslot.Emails.Shared.{
    Buttons,
    Callouts,
    Formatting,
    MeetingComponents,
    MjmlEmail,
    Styles,
    TemplateHelper,
    Text
  }

  alias Tymeslot.Emails.Templates.CalendarSyncError
  alias Tymeslot.Meetings.MeetingLinks
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Utils.DateTimeUtils

  use Gettext, backend: TymeslotWeb.Gettext
  # Mailed to the host, in the host's own language.
  use TymeslotWeb.Gettext.Audience, :host

  @intent :alert

  @type change :: :update | :delete | :replaced

  @doc """
  The email to `meeting`'s organiser, in their locale. `error_reason` is the
  failure, or its stored form (`CalendarSyncError.storable_reason/1`).
  """
  @spec render(map(), change(), term()) :: Email.t()
  def render(meeting, change, error_reason) when change in [:update, :delete, :replaced] do
    RecipientLocale.with_user_id_locale(meeting.organizer_user_id, fn ->
      locale = Gettext.get_locale(TymeslotWeb.Gettext)
      clock = HostClock.for_meeting(meeting, locale)
      start_time = DateTimeUtils.convert_to_timezone(meeting.start_time, clock.timezone)
      title = meeting.title || dgettext("emails_host", "Meeting")

      copy =
        change
        |> copy(title, Formatting.format_date_short(start_time, locale))
        |> Map.merge(%{
          start_time: start_time,
          time_format: clock.time_format,
          locale: locale,
          reason: describe(error_reason),
          place: MeetingTypes.display_location(meeting.location, meeting.location_kind),
          view_url: MeetingLinks.host_view_url(meeting.id)
        })

      MjmlEmail.base_email()
      |> Email.to(CalendarSyncError.recipient(meeting))
      |> Email.subject(copy.subject)
      |> Email.html_body(html_body(copy, meeting))
      |> Email.text_body(text_body(copy, title, meeting))
    end)
  end

  defp copy(:update, title, date) do
    %{
      subject:
        dgettext(
          "emails_integrations",
          "Action required: update \"%{title}\" in your calendar (%{date})",
          title: title,
          date: date
        ),
      headline: dgettext("emails_integrations", "Your calendar is out of date"),
      problem:
        dgettext(
          "emails_integrations",
          "The booking \"%{title}\" changed, but Tymeslot could not change its event in your calendar. The event may still show the earlier time or details, or be missing.",
          title: title
        ),
      to_do:
        dgettext(
          "emails_integrations",
          "Open your calendar and set the event to the details above. If there is no event for this booking, add one."
        )
    }
  end

  defp copy(:delete, title, date) do
    %{
      subject:
        dgettext(
          "emails_integrations",
          "Action required: remove \"%{title}\" from your calendar (%{date})",
          title: title,
          date: date
        ),
      headline: dgettext("emails_integrations", "An event to remove from your calendar"),
      problem:
        dgettext(
          "emails_integrations",
          "The booking \"%{title}\" no longer takes place at the time below, but Tymeslot could not remove its event from your calendar.",
          title: title
        ),
      to_do:
        dgettext(
          "emails_integrations",
          "Open your calendar and delete the event if it is still there. If the booking had been moved, the event may still be at its previous time. Until you delete it, that time may stay blocked on your booking page."
        )
    }
  end

  defp copy(:replaced, title, date) do
    %{
      subject:
        dgettext(
          "emails_integrations",
          "Action required: remove the old event of \"%{title}\" from your calendar (%{date})",
          title: title,
          date: date
        ),
      headline: dgettext("emails_integrations", "A duplicate event in your calendar"),
      problem:
        dgettext(
          "emails_integrations",
          "The booking \"%{title}\" has a new event in your calendar, but Tymeslot could not remove the old one, so the booking may appear twice.",
          title: title
        ),
      to_do:
        dgettext(
          "emails_integrations",
          "Open your calendar. If it shows two events for this booking, delete the one that does not match the details above and keep the other."
        )
    }
  end

  defp html_body(copy, meeting) do
    mjml_content = """
    #{Callouts.alert_box(:cancelled, copy.problem, title: copy.headline)}

    #{Text.title_section(dgettext("emails_integrations", "Meeting Details"))}
    #{MeetingComponents.meeting_details_table(%{date: copy.start_time, start_time: copy.start_time, duration: meeting.duration, location: copy.place, time_format: copy.time_format}, copy.locale)}

    #{Text.title_section(dgettext("emails_integrations", "Action Required"))}

    <mj-text color="#{Styles.ink_soft()}">
      #{copy.to_do}
    </mj-text>

    #{Callouts.alert_box(:alert, copy.reason, title: dgettext("emails_integrations", "Why this happened"))}

    #{Buttons.action_button(@intent, dgettext("emails_host", "View Meeting Details"), copy.view_url, full_width: true)}

    #{Text.system_footer_note(assurance())}
    """

    TemplateHelper.compile_system_template(mjml_content, copy.headline, copy.problem,
      intent: @intent,
      eyebrow: dgettext("emails_integrations", "Action required"),
      stage_title: copy.headline,
      stage_subtitle: assurance()
    )
  end

  defp text_body(copy, title, meeting) do
    """
    #{copy.headline}

    #{copy.problem}

    #{dgettext("emails_integrations", "MEETING DETAILS:")}
    #{title}
    #{dgettext("emails_integrations", "Date:")} #{Formatting.format_date(copy.start_time, copy.locale)}
    #{dgettext("emails_integrations", "Time:")} #{Formatting.format_time(copy.start_time, copy.locale, copy.time_format)}
    #{dgettext("emails_integrations", "Duration:")} #{Formatting.format_duration(meeting.duration, copy.locale)}
    #{dgettext("emails_integrations", "Location:")} #{copy.place || dgettext("emails_integrations", "Not specified")}

    #{dgettext("emails_integrations", "ACTION REQUIRED:")}
    #{copy.to_do}

    #{dgettext("emails_integrations", "Why this happened")}
    #{copy.reason}

    #{dgettext("emails_host", "View meeting:")}
    #{copy.view_url}

    #{assurance()}
    """
  end

  defp assurance,
    do:
      dgettext(
        "emails_integrations",
        "The booking in Tymeslot is up to date. Only your calendar needs changing."
      )

  # Only failures with words of their own are told apart. The rest is an
  # outage, or a term that would tell the host nothing.
  defp describe(error_reason) do
    case CalendarSyncError.restore_reason(error_reason) do
      refused when refused in [:refused, :former_calendar_refused] ->
        dgettext(
          "emails_integrations",
          "Your calendar declined the change. Tymeslot may only be allowed to read it, or the calendar service rejected the event."
        )

      known when is_atom(known) ->
        CalendarSyncError.describe_error(known)

      _unknown ->
        CalendarSyncError.describe_error(:server_error)
    end
  end
end
