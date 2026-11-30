defmodule Tymeslot.Integrations.Calendar.GoogleCalendarLink do
  @moduledoc """
  The address of Google Calendar's new-event form, prefilled with a booked
  meeting, for a booker who keeps their calendar in Google. Following it adds
  the event in the browser: no Google API, no account connection and no
  request from this server, so it works on an instance without internet
  access.

  The event Google saves is a standalone copy: nothing ties it to the
  booking, so a later reschedule or cancellation does not reach it, as it
  reaches an imported `.ics` file. Its text is `EventText`'s, the same as the
  file's, so the reschedule and cancel links are left out of it too: anyone
  holding them can cancel the booking, and calendar events are shared with
  colleagues and assistants.
  """

  use Gettext, backend: TymeslotWeb.Gettext
  use TymeslotWeb.Gettext.Audience, :guest

  alias Tymeslot.Integrations.Calendar.EventText

  @form_url "https://calendar.google.com/calendar/render"

  # The description is the one field without a length limit (the organiser's
  # description, the messages, the custom answers), and Google refuses an
  # over-long address. Capped in UTF-8 bytes, so the encoded address stays
  # within a few kilobytes whatever the script.
  @max_description_bytes 1500
  @ellipsis "…"

  @doc """
  The prefilled form's address for `meeting_details` (the map
  `Tymeslot.Notifications.ContentBuilder.build_appointment_details/1` builds),
  with its text in `locale`.

  The location is the meeting's named place, else its video link, else
  whatever location it records. Times are sent in UTC; an all-day event is
  sent as dates, with the exclusive end date iCalendar also uses.
  """
  @spec url(map(), String.t()) :: String.t()
  def url(meeting_details, locale) do
    Gettext.with_locale(TymeslotWeb.Gettext, locale, fn ->
      params = [
        action: "TEMPLATE",
        text: Map.get(meeting_details, :title) || dgettext("emails", "Meeting"),
        dates: dates(meeting_details),
        details: meeting_details |> EventText.description() |> truncate(),
        location: location(meeting_details)
      ]

      query =
        params
        |> Enum.reject(fn {_key, value} -> value == "" end)
        |> URI.encode_query(:rfc3986)

      @form_url <> "?" <> query
    end)
  end

  defp dates(%{all_day: true, start_date: %Date{} = start_date, end_date: %Date{} = end_date}),
    do: Date.to_iso8601(start_date, :basic) <> "/" <> Date.to_iso8601(end_date, :basic)

  defp dates(%{start_time: start_time, end_time: end_time}),
    do: utc_stamp(start_time) <> "/" <> utc_stamp(end_time)

  defp utc_stamp(datetime),
    do: datetime |> DateTime.shift_zone!("Etc/UTC") |> Calendar.strftime("%Y%m%dT%H%M%SZ")

  defp location(meeting_details) do
    EventText.place(meeting_details) || EventText.video_url(meeting_details) ||
      EventText.recorded_location(meeting_details)
  end

  defp truncate(text) when byte_size(text) <= @max_description_bytes, do: text

  defp truncate(text) do
    budget = @max_description_bytes - byte_size(@ellipsis)

    text
    |> String.graphemes()
    |> Enum.reduce_while({[], 0}, fn grapheme, {kept, size} ->
      size = size + byte_size(grapheme)
      if size > budget, do: {:halt, {kept, size}}, else: {:cont, {[grapheme | kept], size}}
    end)
    |> elem(0)
    |> Enum.reverse()
    |> Enum.join()
    |> Kernel.<>(@ellipsis)
  end
end
