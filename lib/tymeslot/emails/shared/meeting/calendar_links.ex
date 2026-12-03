defmodule Tymeslot.Emails.Shared.Meeting.CalendarLinks do
  @moduledoc """
  The booker's links to add the meeting to their calendar: its `.ics` file
  and Google Calendar's form prefilled with it (`:calendar_ics_url` and
  `:google_calendar_url` in the details). The email also attaches the file,
  but some mail clients hide attachments, and for Google Calendar a file is a
  dead end: it has to be imported by hand.

  Each link is left out when the details carry none: a guest's or the
  organiser's copy, and a meeting whose host has no username.

  The heading names what is added: the booking (`:booked`), or the time a
  meeting moved to (`:moved`). An event added through Google's form is a
  copy nothing updates, so after a move it is the new time that is added,
  beside whatever the booker added before.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Emails.Shared.Meeting.ActionsBar
  alias Tymeslot.Emails.Shared.Sanitise

  @type occasion :: :booked | :moved

  @doc """
  The links as a section of link-style actions under a heading, or `""` when
  there is neither. Must be called within a `Gettext.with_locale` block.
  """
  @spec section(atom(), map(), occasion()) :: String.t()
  def section(intent, details, occasion) do
    actions = for {label, url} <- links(details), do: %{text: label, url: url, style: :secondary}

    ActionsBar.actions_section(intent, heading(occasion), actions)
  end

  @doc """
  The text body's counterpart of `section/3`, led by a blank line; `""` when
  there is neither link. Must be called within a `Gettext.with_locale` block.
  """
  @spec text_section(map(), occasion()) :: String.t()
  def text_section(details, occasion) do
    case for {label, url} <- links(details), Sanitise.safe_url?(url), do: "#{label}: #{url}" do
      [] -> ""
      lines -> "\n\n#{text_heading(occasion)}\n#{Enum.join(lines, "\n")}"
    end
  end

  defp heading(:booked), do: dgettext("emails_booking", "Add it to your calendar")
  defp heading(:moved), do: dgettext("emails_booking", "Add the new time to your calendar")

  defp text_heading(:booked), do: dgettext("emails_booking", "ADD IT TO YOUR CALENDAR:")

  defp text_heading(:moved),
    do: dgettext("emails_booking", "ADD THE NEW TIME TO YOUR CALENDAR:")

  defp links(details) do
    [
      {dgettext("emails_booking", "Add to calendar"), Map.get(details, :calendar_ics_url)},
      {dgettext("emails_booking", "Add to Google Calendar"),
       Map.get(details, :google_calendar_url)}
    ]
  end
end
