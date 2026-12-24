defmodule Tymeslot.Emails.Templates.RegistrationClosed do
  @moduledoc """
  The organiser's email when registration for a planned session
  (`Tymeslot.Meetings.PlannedSessions`) has closed: who signed up, so the
  host can prepare for the session (print a list, order the catering, send
  material) without looking each booking up in the dashboard.

  The payload is `Tymeslot.Emails.AppointmentBuilder.for_organizer_of_group/2`
  for the session, and the roster, one entry per live participant in
  sign-up order: their details, the guests they brought (leaving out any who
  declined) and their answers
  to the type's questions. With people signed up, the roster is also
  attached as a CSV file, one row per participant, for a spreadsheet or a
  printout. When nobody signed up, the email says so, since the host may
  want to call the session off.

  Like every organiser email, it carries no calendar file (see
  `Tymeslot.Emails.Templates.SeatUpdateForOrganizer`).
  """

  import Swoosh.Email

  alias Tymeslot.Emails.RecipientLocale

  alias Tymeslot.Emails.Shared.{
    Formatting,
    MeetingComponents,
    MjmlEmail,
    Sanitise,
    TemplateHelper,
    Text,
    TextBodyHelper
  }

  use Gettext, backend: TymeslotWeb.Gettext
  # Mailed to the host, in the host's own language.
  use TymeslotWeb.Gettext.Audience, :host

  @type entry :: %{
          name: String.t(),
          email: String.t(),
          phone: String.t() | nil,
          company: String.t() | nil,
          message: String.t() | nil,
          guests: [%{name: String.t() | nil, email: String.t()}],
          unnamed_guests: non_neg_integer(),
          answers: [{String.t(), String.t()}]
        }

  @spec render(String.t(), Tymeslot.Emails.EmailService.appointment_details(), [entry()]) ::
          Swoosh.Email.t()
  def render(organizer_email, details, roster) do
    details = Formatting.without_location_note(details)
    locale = RecipientLocale.organizer_locale(details)

    Gettext.with_locale(TymeslotWeb.Gettext, locale, fn ->
      # The host's own day, not the start's UTC one, names the session in the
      # subject and the CSV file.
      meeting_details = TemplateHelper.organizer_meeting_details(details)
      copy = copy(details, meeting_details.date, roster, locale)

      mjml_content = """
      #{Text.centered_text(copy.lead, padding: "8px 0 16px 0")}

      #{MeetingComponents.meeting_details_table(meeting_details, locale)}

      #{if line = seats_line(details, roster), do: Text.centered_text(line, font_size: "14px", padding: "8px 0 8px 0")}

      #{roster_html(roster)}

      #{MeetingComponents.meeting_actions_bar(:confirmed, [%{text: dgettext("emails_host", "Open in dashboard"), url: details.dashboard_url, style: :primary}])}
      """

      stage =
        TemplateHelper.build_organizer_details(details,
          intent: :confirmed,
          eyebrow: dgettext("emails_host", "Registration closed"),
          stage_title: copy.title,
          stage_subtitle: details.meeting_type || ""
        )

      MjmlEmail.base_email(sender: Map.get(details, :email_sender))
      |> to({details.organizer_name, organizer_email})
      |> subject(Sanitise.sanitize_for_header(copy.subject))
      |> html_body(TemplateHelper.compile_template(mjml_content, stage))
      |> text_body(text_body(details, meeting_details, roster, copy, locale))
      |> maybe_attach_csv(roster, meeting_details.date)
    end)
  end

  @doc """
  The roster as CSV: a header row, then one row per participant. Starts
  with a byte order mark so spreadsheet programs read it as UTF-8, and
  neutralises cells a spreadsheet would run as a formula.
  """
  @spec csv([entry()]) :: String.t()
  def csv(roster) do
    questions = roster |> Enum.flat_map(& &1.answers) |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    header =
      [
        dgettext("emails_host", "Name"),
        dgettext("emails_host", "Email"),
        dgettext("emails_host", "Phone"),
        dgettext("emails_host", "Company"),
        dgettext("emails_host", "People"),
        dgettext("emails_host", "Guests"),
        dgettext("emails_host", "Message")
      ] ++ questions

    rows =
      Enum.map(roster, fn entry ->
        answers = Map.new(entry.answers)

        [
          entry.name,
          entry.email,
          entry.phone,
          entry.company,
          people(entry),
          Enum.map_join(entry.guests, "; ", &guest_label/1),
          entry.message
        ] ++ Enum.map(questions, &Map.get(answers, &1))
      end)

    "﻿" <> Enum.map_join([header | rows], "", &csv_row/1)
  end

  defp copy(details, host_date, roster, locale) do
    event = details.meeting_type || ""
    date = Formatting.format_date_short(host_date, locale)

    lead =
      case length(roster) do
        0 ->
          dgettext(
            "emails_host",
            "Nobody signed up for %{event}. If it is not going ahead, you can cancel it in your dashboard.",
            event: event
          )

        count ->
          dngettext(
            "emails_host",
            "%{count} person signed up for %{event}. Here is who is coming.",
            "%{count} people signed up for %{event}. Here is who is coming.",
            count,
            event: event
          )
      end

    %{
      title: dgettext("emails_host", "Registration has closed"),
      lead: lead,
      subject:
        dgettext("emails_host", "Registration closed: %{event} - %{date}",
          event: event,
          date: date
        )
    }
  end

  # How full the session is, guests included: each guest takes a seat.
  defp seats_line(_details, []), do: nil

  defp seats_line(details, roster) do
    taken = Enum.sum_by(roster, &people/1)

    dngettext(
      "emails_host",
      "%{taken} of %{count} spot taken",
      "%{taken} of %{count} spots taken",
      details.capacity,
      taken: taken,
      count: details.capacity
    )
  end

  # The participant and everyone they bring, by name or by number.
  defp people(entry), do: 1 + entry.unnamed_guests + length(entry.guests)

  defp roster_html([]), do: ""

  defp roster_html(roster) do
    items = Enum.map_join(roster, "<br/><br/>\n", &entry_html/1)

    """
    #{Text.section_title(dgettext("emails_host", "Participants"))}
    <mj-section padding="0 0 8px 0">
      <mj-column>
        <mj-text font-size="15px" line-height="1.6" padding="0 24px">
          #{items}
        </mj-text>
      </mj-column>
    </mj-section>
    #{Text.system_footer_note(dgettext("emails_host", "The list is also attached as a CSV file for a spreadsheet."))}
    """
  end

  defp entry_html(entry) do
    lines =
      [
        "<strong>#{Sanitise.sanitize_for_email(entry.name)}</strong>",
        Sanitise.sanitize_for_email(entry.email),
        entry.phone && Sanitise.sanitize_for_email(entry.phone),
        entry.company && Sanitise.sanitize_for_email(entry.company),
        guests_line(entry.guests) && Sanitise.sanitize_for_email(guests_line(entry.guests)),
        people_line(entry)
      ] ++
        Enum.map(entry.answers, fn {label, value} ->
          Sanitise.sanitize_for_email("#{label}: #{value}")
        end) ++
        [
          entry.message &&
            Sanitise.sanitize_for_email(
              dgettext("emails_host", "Message: %{message}", message: entry.message)
            )
        ]

    lines |> Enum.reject(&blank?/1) |> Enum.join("<br/>")
  end

  defp guests_line([]), do: nil

  defp guests_line(guests),
    do:
      dgettext("emails_host", "Guests: %{guests}",
        guests: Enum.map_join(guests, ", ", &guest_label/1)
      )

  defp people_line(%{unnamed_guests: 0}), do: nil

  defp people_line(%{unnamed_guests: guests}) do
    dngettext(
      "emails_host",
      "Booked for %{count} person",
      "Booked for %{count} people",
      guests + 1
    )
  end

  defp guest_label(%{name: name, email: email}) when is_binary(name) and name != "",
    do: "#{name} <#{email}>"

  defp guest_label(%{email: email}), do: email

  defp text_body(details, meeting_details, roster, copy, locale) do
    entries =
      Enum.map_join(roster, "\n", fn entry ->
        entry
        |> entry_text()
        |> Enum.map_join("\n", &("  " <> &1))
        |> String.replace_prefix("  ", "- ")
      end)

    """
    #{copy.title}

    #{copy.lead}

    #{dgettext("emails_host", "MEETING DETAILS:")}
    #{TextBodyHelper.format_meeting_details(meeting_details, locale)}

    #{seats_line(details, roster)}

    #{entries}

    #{dgettext("emails_host", "Open in dashboard")}: #{details.dashboard_url}
    """
  end

  defp entry_text(entry) do
    lines =
      [
        entry.name,
        entry.email,
        entry.phone,
        entry.company,
        guests_line(entry.guests),
        people_line(entry)
      ] ++
        Enum.map(entry.answers, fn {label, value} -> "#{label}: #{value}" end) ++
        [
          entry.message &&
            dgettext("emails_host", "Message: %{message}", message: entry.message)
        ]

    Enum.reject(lines, &blank?/1)
  end

  defp maybe_attach_csv(email, [], _host_date), do: email

  defp maybe_attach_csv(email, roster, host_date) do
    attachment(email, %Swoosh.Attachment{
      filename: "participants-#{Date.to_iso8601(host_date)}.csv",
      content_type: "text/csv",
      data: csv(roster)
    })
  end

  defp csv_row(cells), do: Enum.map_join(cells, ",", &csv_cell/1) <> "\r\n"

  defp csv_cell(nil), do: csv_cell("")

  defp csv_cell(value) do
    value = to_string(value)

    # A cell starting like a formula is run by spreadsheet programs; a
    # leading apostrophe makes it plain text.
    value =
      if String.starts_with?(value, ["=", "+", "-", "@", "\t", "\r"]),
        do: "'" <> value,
        else: value

    "\"" <> String.replace(value, "\"", "\"\"") <> "\""
  end

  defp blank?(nil), do: true
  defp blank?(value), do: String.trim(value) == ""
end
