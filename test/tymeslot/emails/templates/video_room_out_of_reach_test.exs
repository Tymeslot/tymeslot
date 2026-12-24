defmodule Tymeslot.Emails.Templates.VideoRoomOutOfReachTest do
  use Tymeslot.DataCase, async: true
  @moduletag :emails

  alias Ecto.UUID
  alias Tymeslot.Emails.Templates.VideoRoomOutOfReach

  test "one booking is named with its date, and the button opens it" do
    user = insert(:user)
    [meeting] = meetings = meetings(user, 1)
    email = VideoRoomOutOfReach.render(user, "teams", meetings)

    assert email.to == [{user.name, user.email}]
    assert email.subject =~ ~s(Check the video link of "Booking 1" \()

    for body <- [email.text_body, email.html_body] do
      assert body =~ "Booking 1"
      assert body =~ "Microsoft Teams account you have connected"
      assert body =~ "meeting=#{meeting.id}"
    end
  end

  test "a long list names the first twenty and counts the rest" do
    user = insert(:user)
    email = VideoRoomOutOfReach.render(user, "nextcloud_talk", meetings(user, 23))

    assert email.subject == "Check the video links of 23 bookings"

    for body <- [email.text_body, email.html_body] do
      assert body =~ "Booking 20 ("
      refute body =~ "Booking 21 ("
      assert body =~ "3 more bookings"
      refute body =~ "meeting="
    end
  end

  test "is written in the host's language" do
    user = insert(:user, locale: "de")
    email = VideoRoomOutOfReach.render(user, "zoom", meetings(user, 2))

    refute email.subject =~ "Check the video links"
    refute email.text_body =~ "Open each booking"
  end

  defp meetings(user, count) do
    for number <- 1..count do
      %{
        id: UUID.generate(),
        title: "Booking #{number}",
        organizer_user_id: user.id,
        start_time: DateTime.add(~U[2030-03-14 09:30:00Z], number, :day)
      }
    end
  end
end
