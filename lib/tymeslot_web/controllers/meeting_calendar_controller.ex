defmodule TymeslotWeb.MeetingCalendarController do
  @moduledoc """
  Serves a single booked meeting as a downloadable iCalendar (`.ics`) file so
  attendees can add the appointment to their own calendar straight from the
  booking confirmation screen.

  Access is scoped by the organiser's `:username` combined with the unguessable
  meeting `:uid` — the same IDOR-safe lookup the cancel/reschedule routes use.
  An unknown username or a UID that doesn't belong to that organiser returns
  404 so the endpoint reveals nothing about which meetings exist. Responses are
  rate-limited per client IP.

  A seat on a group meeting is downloaded under its management token
  instead (`seat/2`): the file is the participant's own calendar entry, the
  one their emails invite them to, and a token naming no live seat is a 404.
  The group meeting's own uid exports nothing.

  `google/2` and `seat_google/2` are the same entries opened in Google
  Calendar: a redirect to its prefilled new-event form, under the same access
  rules, and refused for a request still awaiting the host's approval
  (`Tymeslot.Meetings.CalendarExport`). Building the address on each visit
  means a link in an older email still adds the meeting's current time, and
  nothing once it is cancelled.
  """

  use TymeslotWeb, :controller
  use TymeslotWeb.Gettext.Audience, :guest

  alias Tymeslot.Meetings
  alias Tymeslot.Profiles
  alias Tymeslot.Security.RateLimiter
  alias TymeslotWeb.Helpers.ClientIP

  @spec show(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def show(conn, %{"username" => username, "meeting_uid" => uid}),
    do: rate_limited(conn, &serve(&1, username, uid, :ics))

  @spec seat(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def seat(conn, %{"token" => token}), do: rate_limited(conn, &serve_seat(&1, token, :ics))

  @spec google(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def google(conn, %{"username" => username, "meeting_uid" => uid}),
    do: rate_limited(conn, &serve(&1, username, uid, :google))

  @spec seat_google(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def seat_google(conn, %{"token" => token}),
    do: rate_limited(conn, &serve_seat(&1, token, :google))

  # One limit for every format: each request is one lookup of a meeting uid
  # or seat token, which is what the limit protects.
  defp rate_limited(conn, serve) do
    case RateLimiter.check(:meeting_ics, ClientIP.get(conn)) do
      :ok -> serve.(conn)
      {:error, :rate_limited, _message} -> send_status(conn, 429)
    end
  end

  defp serve_seat(conn, token, format) do
    case Meetings.seat_calendar_export(token, format) do
      {:ok, entry} -> send_entry(conn, entry, format, "meeting.ics")
      {:error, :not_found} -> send_status(conn, 404)
    end
  end

  defp serve(conn, username, uid, format) do
    with %{user_id: organizer_user_id} <- Profiles.get_profile_by_username(username),
         {:ok, entry} <- Meetings.calendar_export(uid, organizer_user_id, format) do
      send_entry(conn, entry, format, "meeting-#{uid}.ics")
    else
      _not_found -> send_status(conn, 404)
    end
  end

  defp send_entry(conn, ics, :ics, filename) do
    conn
    |> put_resp_content_type("text/calendar")
    |> put_resp_header("content-disposition", ~s(attachment; filename="#{filename}"))
    |> send_resp(200, ics)
  end

  # Google is told nothing about where the visitor came from, not even this
  # instance's address.
  defp send_entry(conn, google_url, :google, _filename) do
    conn
    |> put_resp_header("referrer-policy", "no-referrer")
    |> redirect(external: google_url)
  end

  defp send_status(conn, status) do
    conn |> put_resp_content_type("text/plain") |> send_resp(status, "")
  end
end
