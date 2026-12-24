defmodule Tymeslot.Telegram.MessageBuilder do
  @moduledoc """
  Builds formatted Telegram HTML messages for meeting events.
  All user-provided data is HTML-escaped before insertion.

  Times are rendered in the timezone the caller passes, which is the
  organiser's: these messages go to the organiser's own chat, so the attendee's
  timezone would leave them converting every booking by hand.
  """

  alias Phoenix.HTML
  alias Tymeslot.Meetings.AttendeeName
  alias Tymeslot.Meetings.HostManaged
  alias Tymeslot.Meetings.MeetingLinks
  alias Tymeslot.Notifications.Actor
  alias Tymeslot.Notifications.BookingDetails
  alias Tymeslot.Notifications.EventTypes

  # Matched by name rather than wire literal; any other name (a job queued
  # before an event was renamed) falls through to the generic clause.
  @created EventTypes.to_event_type(:meeting_created)
  @cancelled EventTypes.to_event_type(:meeting_cancelled)
  @rescheduled EventTypes.to_event_type(:meeting_rescheduled)
  @requested EventTypes.to_event_type(:meeting_requested)
  @declined EventTypes.to_event_type(:meeting_declined)
  @request_expired EventTypes.to_event_type(:meeting_request_expired)
  @series_created EventTypes.to_event_type(:meeting_series_created)
  @series_cancelled EventTypes.to_event_type(:meeting_series_cancelled)
  @series_requested EventTypes.to_event_type(:meeting_series_requested)
  @series_declined EventTypes.to_event_type(:meeting_series_declined)
  @series_request_expired EventTypes.to_event_type(:meeting_series_request_expired)

  @doc """
  Builds the message for a given event and meeting.

  `series` is the event's `series` object
  (`Tymeslot.BookingSeries.Automation`); a series event counts its
  sessions from it, and names the first of them, which `meeting` is. A
  package arrives on the same events and is worded as its dates.

  `acted_by` is who cancelled or moved the meeting; without it the message
  says only what happened.
  """
  @spec build_message(
          String.t(),
          %{atom() => term()},
          String.t(),
          map() | nil,
          Actor.t() | nil
        ) :: String.t()
  def build_message(event_type, meeting, timezone, series \\ nil, acted_by \\ nil)

  def build_message(@series_created, meeting, timezone, series, _acted_by) do
    {title, booked, join} = booked_wording(series)

    String.trim("""
    #{emoji(:calendar)} <b>#{title}</b>

    <b>#{esc(attendee_name(meeting))}</b> booked #{booked} of <i>#{esc(type_name(meeting))}</i>, starting #{format_time(meeting, timezone)}
    #{email_line(meeting)}\
    #{video_line(meeting, join)}\
    #{details_block(meeting)}\
    #{link_line(meeting)}\
    """)
  end

  def build_message(@series_cancelled, meeting, _timezone, series, acted_by) do
    {title, _remaining, _verb} = cancelled_wording(series)

    String.trim("""
    #{emoji(:cancel)} <b>#{title}</b>

    #{series_cancelled_line(meeting, series, acted_by)}
    #{cancellation_reason(meeting)}\
    #{link_line(meeting)}\
    """)
  end

  def build_message(@series_requested, meeting, timezone, series, _acted_by) do
    String.trim("""
    #{emoji(:calendar)} <b>New Series Request</b>

    <b>#{esc(attendee_name(meeting))}</b> asked for #{session_count(series)} sessions of <i>#{esc(type_name(meeting))}</i>, starting #{format_time(meeting, timezone)}
    #{email_line(meeting)}\
    #{deadline_line(meeting, timezone)}\
    #{details_block(meeting)}\
    #{link_line(meeting)}\
    """)
  end

  def build_message(@series_declined, meeting, _timezone, series, _acted_by) do
    String.trim("""
    #{emoji(:cancel)} <b>Series Request Declined</b>

    <b>#{esc(attendee_name(meeting))}</b>'s request for #{session_count(series)} sessions of <i>#{esc(type_name(meeting))}</i> was declined
    #{decline_line(meeting)}\
    #{link_line(meeting)}\
    """)
  end

  def build_message(@series_request_expired, meeting, _timezone, series, _acted_by) do
    String.trim("""
    #{emoji(:cancel)} <b>Series Request Expired</b>

    <b>#{esc(attendee_name(meeting))}</b>'s request for #{session_count(series)} sessions of <i>#{esc(type_name(meeting))}</i> expired
    Nobody responded before the deadline, so the slots were released.
    #{link_line(meeting)}\
    """)
  end

  def build_message(@created, meeting, timezone, _series, _acted_by) do
    String.trim("""
    #{emoji(:calendar)} <b>New Meeting</b>

    #{booked_line(meeting)}
    #{emoji(:clock)} #{format_time(meeting, timezone)}
    #{email_line(meeting)}\
    #{video_line(meeting)}\
    #{details_block(meeting)}\
    #{link_line(meeting)}\
    """)
  end

  def build_message(@cancelled, meeting, timezone, _series, acted_by) do
    String.trim("""
    #{emoji(:cancel)} <b>Meeting Cancelled</b>

    #{acted_line(acted_by, "cancelled", meeting)}
    #{emoji(:clock)} #{format_time(meeting, timezone)}
    #{cancellation_reason(meeting)}\
    #{link_line(meeting)}\
    """)
  end

  def build_message(@rescheduled, meeting, timezone, _series, acted_by) do
    String.trim("""
    #{emoji(:reschedule)} <b>Meeting Rescheduled</b>

    #{acted_line(acted_by, "moved", meeting)}
    #{emoji(:clock)} #{format_time(meeting, timezone)}
    #{email_line(meeting)}\
    #{video_line(meeting)}\
    #{details_block(meeting)}\
    #{link_line(meeting)}\
    """)
  end

  def build_message(@requested, meeting, timezone, _series, _acted_by) do
    String.trim("""
    #{emoji(:calendar)} <b>New Booking Request</b>

    <b>#{esc(attendee_name(meeting))}</b> asked for <i>#{esc(meeting_title(meeting))}</i>
    #{emoji(:clock)} #{format_time(meeting, timezone)}
    #{email_line(meeting)}\
    #{deadline_line(meeting, timezone)}\
    #{details_block(meeting)}\
    #{link_line(meeting)}\
    """)
  end

  def build_message(@declined, meeting, timezone, _series, _acted_by) do
    String.trim("""
    #{emoji(:cancel)} <b>Booking Request Declined</b>

    <b>#{esc(attendee_name(meeting))}</b> — <i>#{esc(meeting_title(meeting))}</i>
    #{emoji(:clock)} #{format_time(meeting, timezone)}
    #{decline_line(meeting)}\
    #{link_line(meeting)}\
    """)
  end

  def build_message(@request_expired, meeting, timezone, _series, _acted_by) do
    String.trim("""
    #{emoji(:cancel)} <b>Booking Request Expired</b>

    <b>#{esc(attendee_name(meeting))}</b> — <i>#{esc(meeting_title(meeting))}</i>
    #{emoji(:clock)} #{format_time(meeting, timezone)}
    Nobody responded before the deadline, so the slot was released.
    #{link_line(meeting)}\
    """)
  end

  def build_message(event_type, meeting, timezone, _series, _acted_by) do
    String.trim("""
    #{emoji(:calendar)} <b>Meeting Update</b>

    <b>#{esc(attendee_name(meeting))}</b> — <i>#{esc(meeting_title(meeting))}</i>
    #{emoji(:clock)} #{format_time(meeting, timezone)}
    #{email_line(meeting)}\
    Event: #{esc(event_type)}\
    #{link_line(meeting)}\
    """)
  end

  @spec build_test_message() :: String.t()
  def build_test_message do
    "#{emoji(:check)} <b>Tymeslot Test</b>\n\nThis is a test message from your Tymeslot integration. If you see this, notifications are working correctly!"
  end

  # Private helpers

  # What was booked or cancelled, in the host's own words for it: a package
  # is made of dates, any other series of sessions.
  defp booked_wording(%{"mode" => "package"} = series),
    do:
      {"New Package Booked", "a package of #{session_count(series)} dates", "Join the first date"}

  defp booked_wording(series),
    do: {"New Series Booked", "#{session_count(series)} sessions", "Join the first session"}

  defp cancelled_wording(%{"mode" => "package"} = series) do
    case session_count(series) do
      1 -> {"Package Cancelled", "last remaining date", "was"}
      count -> {"Package Cancelled", "#{count} remaining dates", "were"}
    end
  end

  defp cancelled_wording(series) do
    case session_count(series) do
      1 -> {"Series Cancelled", "last remaining session", "was"}
      count -> {"Series Cancelled", "#{count} remaining sessions", "were"}
    end
  end

  # The sessions a series event is about: those it lists, else the count
  # the series has.
  defp session_count(%{"sessions" => [_first | _rest] = sessions}), do: length(sessions)
  defp session_count(%{"count" => count}) when is_integer(count), do: count
  defp session_count(_series), do: "several"

  # A series is of a meeting type; the meeting's own title names the
  # attendee as well.
  defp type_name(meeting), do: Map.get(meeting, :meeting_type) || meeting_title(meeting)

  defp esc(nil), do: ""

  defp esc(text) when is_binary(text) do
    text
    |> HTML.html_escape()
    |> HTML.safe_to_string()
  end

  # The attendee's name, or their address where they have no name of their
  # own (a meeting the host manages names its first guest by their address).
  defp attendee_name(meeting) do
    AttendeeName.display_name(meeting) || meeting.attendee_email
  end

  # Who booked it. A meeting the host manages is arranged by the host alone,
  # so the guest in its attendee fields is who it is with.
  defp booked_line(meeting) do
    if HostManaged.managed?(meeting),
      do: with_line("You arranged", meeting),
      else: "<b>#{esc(attendee_name(meeting))}</b> booked <i>#{esc(meeting_title(meeting))}</i>"
  end

  # Who cancelled or moved a meeting. The chat may be a team's, so the host is
  # named as such rather than as "you".
  defp acted_line(:attendee, verb, meeting),
    do: "<b>#{esc(attendee_name(meeting))}</b> #{verb} <i>#{esc(meeting_title(meeting))}</i>"

  defp acted_line(:host, verb, meeting), do: with_line("The host #{verb}", meeting)

  defp acted_line(:calendar, verb, meeting),
    do: with_line("#{String.capitalize(verb)} in the host's calendar:", meeting)

  defp acted_line(nil, verb, meeting), do: with_line(String.capitalize(verb), meeting)

  defp series_cancelled_line(meeting, series, acted_by) do
    {_title, remaining, verb} = cancelled_wording(series)
    name = "<b>#{esc(attendee_name(meeting))}</b>"
    sessions = "#{remaining} of <i>#{esc(type_name(meeting))}</i>"

    case acted_by do
      :attendee -> "#{name} cancelled their #{sessions}"
      :host -> "The host cancelled #{name}'s #{sessions}"
      :calendar -> "#{name}'s #{sessions} #{verb} cancelled in the host's calendar"
      nil -> "#{name}'s #{sessions} #{verb} cancelled"
    end
  end

  defp with_line(verb, meeting),
    do: "#{verb} <i>#{esc(meeting_title(meeting))}</i> with <b>#{esc(attendee_name(meeting))}</b>"

  # The address on a line of its own, unless the name line already shows it.
  defp email_line(meeting) do
    case {AttendeeName.display_name(meeting), meeting.attendee_email} do
      {nil, _email} -> ""
      {_name, email} -> "#{emoji(:email)} #{esc(email)}\n"
    end
  end

  defp meeting_title(%{title: title}), do: title || "Meeting"

  defp format_time(meeting, timezone) do
    start_time =
      case DateTime.shift_zone(meeting.start_time, timezone) do
        {:ok, dt} -> dt
        _error -> meeting.start_time
      end

    end_time =
      case DateTime.shift_zone(meeting.end_time, timezone) do
        {:ok, dt} -> dt
        _error -> meeting.end_time
      end

    date = Calendar.strftime(start_time, "%a %d %b %Y")
    start_str = Calendar.strftime(start_time, "%H:%M")

    if DateTime.to_date(end_time) == DateTime.to_date(start_time) do
      "#{date}, #{start_str}\u2013#{Calendar.strftime(end_time, "%H:%M")} (#{esc(timezone)})"
    else
      "#{date}, #{start_str} \u2013 #{Calendar.strftime(end_time, "%a %d %b %H:%M")} (#{esc(timezone)})"
    end
  end

  # The organiser's own join link: on providers that issue separate host and
  # guest URLs, `attendee_video_url` would let them in without host controls.
  defp video_line(meeting, label \\ "Join video call") do
    video_url = meeting.organizer_video_url || meeting.meeting_url

    if safe_url?(video_url) do
      "\n#{emoji(:video)} <a href=\"#{esc(video_url)}\">#{label}</a>"
    else
      ""
    end
  end

  defp safe_url?(url) when is_binary(url) do
    String.starts_with?(url, "https://") or String.starts_with?(url, "http://")
  end

  defp safe_url?(_url), do: false

  defp cancellation_reason(meeting) do
    reason = Map.get(meeting, :cancellation_reason)

    if reason && String.trim(reason) != "" do
      "\n#{emoji(:note)} Reason: #{esc(reason)}"
    else
      ""
    end
  end

  defp deadline_line(meeting, timezone) do
    case Map.get(meeting, :approval_deadline_at) do
      %DateTime{} = deadline ->
        local =
          case DateTime.shift_zone(deadline, timezone) do
            {:ok, dt} -> dt
            _error -> deadline
          end

        "\n#{emoji(:note)} Respond by #{Calendar.strftime(local, "%a %d %b %Y, %H:%M")}"

      _none ->
        ""
    end
  end

  defp decline_line(meeting) do
    case Map.get(meeting, :decline_reason) do
      reason when is_binary(reason) and reason != "" -> "\n#{emoji(:note)} Reason: #{esc(reason)}"
      _none -> ""
    end
  end

  # What the booker told the organiser: contact details, where to meet, their
  # notes and their answers, each block led by a blank line.
  defp details_block(meeting) do
    details = BookingDetails.from_meeting(meeting)

    [contact_lines(details), note_lines(details), answer_lines(details)]
    |> Enum.reject(&(&1 == []))
    |> Enum.map_join(fn lines -> "\n\n" <> Enum.join(lines, "\n") end)
  end

  defp contact_lines(details) do
    people = if details.people, do: ["#{emoji(:people)} #{details.people} people"], else: []

    people ++
      for {key, icon} <- [location: :location, phone: :phone, company: :company],
          value = details[key],
          do: "#{emoji(icon)} #{esc(value)}"
  end

  defp note_lines(%{note: nil}), do: []
  defp note_lines(%{note: note}), do: ["#{emoji(:note)} #{esc(note)}"]

  defp answer_lines(%{answers: answers, more_answers: more}) do
    lines = Enum.map(answers, fn {label, value} -> "<b>#{esc(label)}</b>: #{esc(value)}" end)

    case more do
      0 -> lines
      1 -> lines ++ ["<i>1 more answer in the dashboard</i>"]
      n -> lines ++ ["<i>#{n} more answers in the dashboard</i>"]
    end
  end

  defp link_line(meeting) do
    case Map.get(meeting, :id) do
      id when is_binary(id) ->
        "\n\n<a href=\"#{esc(MeetingLinks.host_view_url(id))}\">View in dashboard</a>"

      _none ->
        ""
    end
  end

  defp emoji(:calendar), do: "\u{1F4C5}"
  defp emoji(:clock), do: "\u{1F550}"
  defp emoji(:email), do: "\u{1F4E7}"
  defp emoji(:cancel), do: "\u274C"
  defp emoji(:reschedule), do: "\u{1F504}"
  defp emoji(:video), do: "\u{1F4F9}"
  defp emoji(:note), do: "\u{1F4DD}"
  defp emoji(:check), do: "\u2705"
  defp emoji(:location), do: "\u{1F4CD}"
  defp emoji(:people), do: "\u{1F465}"
  defp emoji(:phone), do: "\u{1F4DE}"
  defp emoji(:company), do: "\u{1F3E2}"
end
