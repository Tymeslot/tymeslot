defmodule Tymeslot.Meetings.AttendeeView do
  @moduledoc """
  A meeting as its attendee reads it, for a page or a template that renders
  the meeting itself: their copies of its texts
  (`Tymeslot.ContentTranslations.AttendeeTexts.as_read_in/2`) and its title
  in their language, the type named as they read it
  (`Tymeslot.Meetings.BookingTitle.localise_with_type/2`).
  """

  alias Tymeslot.ContentTranslations.AttendeeTexts
  alias Tymeslot.Locales
  alias Tymeslot.Meetings.BookingTitle

  @doc """
  `meeting` as its attendee reads it in `locale`. `locale` is a stored one,
  normalised as their emails normalise it (`Tymeslot.Meetings.Recipient`):
  one no longer supported, or none, is the booking pages' fallback.
  """
  @spec build(map(), String.t() | nil) :: map()
  def build(meeting, locale) do
    attendee_meeting =
      AttendeeTexts.as_read_in(
        meeting,
        Locales.acceptable(locale, :booking) || Locales.booking_default_locale()
      )

    %{
      attendee_meeting
      | title: BookingTitle.localise_with_type(meeting, attendee_meeting.meeting_type)
    }
  end
end
