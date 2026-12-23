defmodule Tymeslot.Emails.Shared.MeetingComponents do
  @moduledoc """
  Public façade for the meeting-related email components.

  Each concern lives in a focused sibling module under
  `Tymeslot.Emails.Shared.Meeting.*`; this module re-exports them so callers
  have a single entry point for everything that renders a meeting inside an
  email.

  Sub-modules:

  - `Meeting.Hero` — the typographic hero block (`meeting_details_table/2`).
  - `Meeting.VideoSection` — the ticket-stub join CTA (`video_meeting_section/3`)
    and the reminder pill (`time_alert_badge/2`).
  - `Meeting.ActionsBar` — the reschedule / cancel link row
    (`meeting_actions_bar/2`, and `actions_section/4` with its heading).
  - `Meeting.Attendee` — the organiser-facing attendee table
    (`attendee_info_section/2`, or the guests of a meeting nobody booked
    through `counterpart_section/2`) and the attendee-message callout
    (`attendee_message_box/2`).
  - `Meeting.Notes` — the organiser-note callout for guest-facing emails
    (`organizer_note_box/2`).
  - `Meeting.Description` — the description the organiser wrote for the
    meeting (`description_section/1`, `description_text/1`).
  - `Meeting.CustomAnswers` — the snapshotted custom-field answers table
    (`custom_answers_section/1`).
  - `Meeting.CalendarLinks` — the booker's or a guest's links to add the
    meeting to their calendar (`calendar_links_section/4`,
    `calendar_links_text/3`).
  """

  alias Tymeslot.Emails.Shared.Meeting.{
    ActionsBar,
    Attendee,
    CalendarLinks,
    CustomAnswers,
    Description,
    Hero,
    Notes,
    VideoSection
  }

  defdelegate meeting_details_table(details, locale), to: Hero

  defdelegate video_meeting_section(intent, meeting_url), to: VideoSection
  defdelegate video_meeting_section(intent, meeting_url, opts), to: VideoSection
  defdelegate time_alert_badge(intent, time_text), to: VideoSection

  defdelegate meeting_actions_bar(intent, actions), to: ActionsBar
  defdelegate actions_section(intent, title, actions), to: ActionsBar
  defdelegate actions_section(intent, title, actions, opts), to: ActionsBar

  defdelegate attendee_info_section(intent, attendee), to: Attendee
  defdelegate counterpart_section(intent, details), to: Attendee
  defdelegate attendee_message_box(intent, message), to: Attendee
  defdelegate organizer_note_box(intent, note), to: Notes
  defdelegate description_section(details), to: Description, as: :section
  defdelegate description_text(details), to: Description, as: :text_section

  defdelegate custom_answers_section(appointment_details), to: CustomAnswers

  defdelegate calendar_links_section(intent, details, occasion, audience \\ :booker),
    to: CalendarLinks,
    as: :section

  defdelegate calendar_links_text(details, occasion, audience \\ :booker),
    to: CalendarLinks,
    as: :text_section
end
