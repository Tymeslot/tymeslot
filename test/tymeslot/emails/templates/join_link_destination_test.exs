defmodule Tymeslot.Emails.Templates.JoinLinkDestinationTest do
  @moduledoc """
  Every booking email that turns a video link into a Join button or link
  prints the host it opens beside it, so a link to somewhere other than a
  meeting cannot hide behind the button's label.
  """

  use ExUnit.Case, async: true

  @moduletag :emails

  import Tymeslot.EmailTestHelpers

  alias Tymeslot.Emails.Templates.{
    AppointmentConfirmation,
    AppointmentReminder,
    AppointmentRescheduled,
    SeriesConfirmation
  }

  @room "https://login.example.net/meeting/room-1"

  defp details do
    build_appointment_details(%{
      meeting_url: @room,
      organizer_video_url: @room <> "?role=host",
      attendee_video_url: @room <> "?role=guest",
      guest_video_url: @room,
      guest_name: "Greg Guest"
    })
  end

  for template <- [AppointmentConfirmation, AppointmentReminder, AppointmentRescheduled],
      role <- [:attendee, :guest, :organizer] do
    test "#{inspect(template)} names the host under the #{role}'s Join button" do
      email = unquote(template).render(unquote(role), "someone@example.com", details())

      assert email.html_body =~ ~s(href="#{@room})
      assert email.html_body =~ "Opens login.example.net"
    end
  end

  test "a series names the host beside each session's join link" do
    details = build_series_details(2)
    email = SeriesConfirmation.render(:attendee, "ada@example.com", details)

    [session | _rest] = details.sessions
    host = URI.parse(session.attendee_video_url).host

    assert email.html_body =~ "Join the video call"
    assert email.html_body =~ "Opens #{host}"
  end

  test "an email with no video link names no host" do
    details =
      build_appointment_details(%{
        meeting_url: nil,
        organizer_video_url: nil,
        attendee_video_url: nil
      })

    email = AppointmentConfirmation.render(:attendee, "someone@example.com", details)

    refute email.html_body =~ "Opens "
  end
end
