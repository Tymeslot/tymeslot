defmodule TymeslotWeb.Helpers.MeetingTimeFormat do
  @moduledoc """
  Formats when a meeting is for the public token-authenticated pages
  (guest RSVP, seat management).

  These pages render for a recipient who has no session, so the string is
  built from the current Gettext locale and an explicit timezone. The caller
  decides both: the seat pages put the participant's stored locale and pass
  their stored timezone, the guest RSVP pages keep the request's locale.
  """

  alias Tymeslot.Utils.DateTimeUtils
  alias Tymeslot.Utils.LocaleFormat

  @doc """
  Renders the meeting's start and end in `timezone`, suffixed with the zone
  they are shown in; an end on a later day carries its date. Falls back to the
  stored UTC times when the zone cannot be resolved, so the page still states
  a time rather than nothing.
  """
  @spec format_when(map(), String.t() | nil) :: String.t()
  def format_when(meeting, timezone) do
    locale = Gettext.get_locale(TymeslotWeb.Gettext)
    {starts, zone} = DateTimeUtils.shift_or_utc(meeting.start_time, timezone)
    {ends, _zone} = DateTimeUtils.shift_or_utc(meeting.end_time, timezone)

    finish =
      if DateTime.to_date(starts) == DateTime.to_date(ends),
        do: LocaleFormat.format_time(ends, locale),
        else: LocaleFormat.format_weekday_datetime(ends, locale)

    "#{LocaleFormat.format_weekday_datetime(starts, locale)} – #{finish} (#{zone})"
  end
end
