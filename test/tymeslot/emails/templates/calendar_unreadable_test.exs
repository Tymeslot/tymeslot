defmodule Tymeslot.Emails.Templates.CalendarUnreadableTest do
  use Tymeslot.DataCase, async: true

  @moduletag :emails
  @moduletag :calendar

  import Tymeslot.Test.DirectEmailSends

  alias Tymeslot.Emails.Delivery
  alias Tymeslot.Emails.EmailService.IntegrationEmails
  alias Tymeslot.Emails.Templates.CalendarUnreadable

  # Exercises sends directly rather than through the job that makes them.
  setup :allow_direct_sends

  @integration %{id: 1, name: "Work Nextcloud"}
  @user %{id: 1, email: "unreadable-calendar-owner@example.com", name: "Olivia"}

  test "names the calendar and its connection, and says what offers times again" do
    email = CalendarUnreadable.render(@user, @integration, "Team")

    assert email.to == [{"Olivia", "unreadable-calendar-owner@example.com"}]
    assert email.subject == "Your booking page offers no times: “Team” cannot be read"

    for body <- [email.html_body, email.text_body] do
      assert body =~ "Work Nextcloud"
      assert body =~ "refuses Tymeslot access to the calendar"
      assert body =~ "share it with you again"
      assert body =~ "deselect it in your calendar settings"
      assert body =~ "/dashboard/integrations?tab=calendars"
    end

    refute email.text_body =~ "<mj-"
  end

  # The name comes from the calendar server, and lands in a header.
  test "escapes the calendar's name in the markup and keeps line breaks out of the subject" do
    assert %{html_body: html} = CalendarUnreadable.render(@user, @integration, "<b>x</b>")
    refute html =~ "<b>x</b>"

    email = CalendarUnreadable.render(@user, @integration, "Team\r\nBcc: x@example.com")

    assert Delivery.sanitise_headers(email).subject ==
             "Your booking page offers no times: “Team Bcc: x@example.com” cannot be read"
  end

  test "goes to the owner, in their language" do
    user = insert(:user, locale: "de")

    assert {:ok, _result} =
             IntegrationEmails.send_calendar_unreadable_notification(user, @integration, "Team")

    assert_received {:email, email}
    assert [{_name, address}] = email.to
    assert address == user.email
    assert email.subject =~ "Team"
    refute email.subject =~ "Your booking page"
  end
end
