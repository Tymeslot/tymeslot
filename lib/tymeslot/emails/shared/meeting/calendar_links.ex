defmodule Tymeslot.Emails.Shared.Meeting.CalendarLinks do
  @moduledoc """
  The reader's links to add the meeting to their calendar: its `.ics` file
  and Google Calendar's form prefilled with it. The email also attaches the
  file, but some mail clients hide attachments, and for Google Calendar a file
  is a dead end: it has to be imported by hand.

  The booker's and a guest's links are separate keys in the details. The
  booker's (`:calendar_ics_url`, `:google_calendar_url`) carry the uid that
  lets its holder cancel the booking, so a guest's copy reads only the
  guest's own (`:guest_calendar_ics_url`, `:guest_google_calendar_url`).

  Each link is left out when the details carry none: the organiser's copy,
  and the booker's for a meeting whose host has no username.

  The heading names what is added: the booking (`:booked`), or the time a
  meeting moved to (`:moved`). An event added through Google's form is a
  copy nothing updates, so after a move it is the new time that is added,
  beside whatever the reader added before.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Emails.Shared.Meeting.ActionsBar
  alias Tymeslot.Emails.Shared.Sanitise

  @type occasion :: :booked | :moved
  @type audience :: :booker | :guest

  @doc """
  The links as a section of link-style actions under a heading, or `""` when
  there is neither. Must be called within a `Gettext.with_locale` block.
  """
  @spec section(atom(), map(), occasion(), audience()) :: String.t()
  def section(intent, details, occasion, audience \\ :booker) do
    actions =
      for {label, url} <- links(details, audience),
          do: %{text: label, url: url, style: :secondary}

    ActionsBar.actions_section(intent, heading(occasion), actions)
  end

  @doc """
  The text body's counterpart of `section/4`, led by a blank line; `""` when
  there is neither link. Must be called within a `Gettext.with_locale` block.
  """
  @spec text_section(map(), occasion(), audience()) :: String.t()
  def text_section(details, occasion, audience \\ :booker) do
    case for {label, url} <- links(details, audience),
             Sanitise.safe_url?(url),
             do: "#{label}: #{url}" do
      [] -> ""
      lines -> "\n\n#{text_heading(occasion)}\n#{Enum.join(lines, "\n")}"
    end
  end

  defp heading(:booked), do: dgettext("emails_booking", "Add it to your calendar")
  defp heading(:moved), do: dgettext("emails_booking", "Add the new time to your calendar")

  defp text_heading(:booked), do: dgettext("emails_booking", "ADD IT TO YOUR CALENDAR:")

  defp text_heading(:moved),
    do: dgettext("emails_booking", "ADD THE NEW TIME TO YOUR CALENDAR:")

  defp links(details, audience) do
    {ics_key, google_key} = link_keys(audience)

    [
      {dgettext("emails_booking", "Add to calendar"), Map.get(details, ics_key)},
      {dgettext("emails_booking", "Add to Google Calendar"), Map.get(details, google_key)}
    ]
  end

  defp link_keys(:booker), do: {:calendar_ics_url, :google_calendar_url}
  defp link_keys(:guest), do: {:guest_calendar_ics_url, :guest_google_calendar_url}
end
