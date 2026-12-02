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
  (`Tymeslot.Meetings.CalendarExport`). The address is built on each visit
  from the meeting as it stands, so a meeting's link adds its current time
  and nothing once it is cancelled; a seat's link stops resolving once the
  seat is given up or moved, since a move issues a new token.

  These links are followed in a browser, most often from an email, so a
  refusal is a short page saying why (`TymeslotWeb.MeetingCalendarHTML`),
  with the 404 or 429 status, in the visitor's browser language.
  """

  use TymeslotWeb, :controller
  use Gettext, backend: TymeslotWeb.Gettext
  use TymeslotWeb.Gettext.Audience, :guest

  alias Tymeslot.Meetings
  alias Tymeslot.Profiles
  alias Tymeslot.Security.RateLimiter
  alias TymeslotWeb.Helpers.ClientIP
  alias TymeslotWeb.Plugs.LocalePlug

  # No session in these pipelines, so the refusal page takes the browser's
  # language.
  plug LocalePlug, surface: :booking, session: false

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
      {:error, :rate_limited, _message} -> refuse(conn, :too_many_requests)
    end
  end

  defp serve_seat(conn, token, format) do
    case Meetings.seat_calendar_export(token, format) do
      {:ok, entry} -> send_entry(conn, entry, format, "meeting.ics")
      {:error, :not_found} -> refuse(conn, :not_found)
    end
  end

  defp serve(conn, username, uid, format) do
    with %{user_id: organizer_user_id} <- Profiles.get_profile_by_username(username),
         {:ok, entry} <- Meetings.calendar_export(uid, organizer_user_id, format) do
      send_entry(conn, entry, format, "meeting-#{uid}.ics")
    else
      _not_found -> refuse(conn, :not_found)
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

  # A refusal renders as HTML whatever format the route negotiated: the `.ics`
  # route accepts `ics`, which a browser's `*/*` selects.
  defp refuse(conn, :not_found) do
    title = dgettext("booking_manage", "This meeting can't be added to a calendar")
    render_refusal(conn, :not_found, :unavailable, title)
  end

  defp refuse(conn, :too_many_requests) do
    title = dgettext("booking_manage", "Too many attempts")
    render_refusal(conn, :too_many_requests, :too_many_requests, title)
  end

  defp render_refusal(conn, status, template, title) do
    conn
    |> put_status(status)
    |> put_format("html")
    |> put_root_layout(html: {TymeslotWeb.Layouts, :root})
    |> put_layout(html: false)
    |> render(template, page_title: title, legal_links: Profiles.public_legal_links(nil))
  end
end
