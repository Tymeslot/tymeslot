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
  @team %{name: "Team", takes_bookings?: false}
  @user %{id: 1, email: "unreadable-calendar-owner@example.com", name: "Olivia"}

  test "names the calendar and its connection, and says what offers times again" do
    email = CalendarUnreadable.render(@user, @integration, @team)

    assert email.to == [{"Olivia", "unreadable-calendar-owner@example.com"}]
    assert email.subject == "Your booking page offers no times: “Team” cannot be read"

    for body <- [email.html_body, email.text_body] do
      assert body =~ "Work Nextcloud"
      assert body =~ "refuses Tymeslot access to the calendar"
      assert body =~ "share it with you again"
      assert body =~ "“Off” in your calendar settings"
      assert body =~ "/dashboard/integrations?tab=calendars"
    end

    refute email.text_body =~ "<mj-"
    refute email.text_body =~ "Bookings go into"
  end

  # Such a calendar can be set to neither while they do.
  test "says to move the bookings first when they go into the calendar" do
    email = CalendarUnreadable.render(@user, @integration, %{@team | takes_bookings?: true})

    for body <- [email.html_body, email.text_body] do
      assert body =~ "Bookings go into “Team”."
      assert body =~ "choose another calendar for them"
    end
  end

  # The name comes from the calendar server, and lands in a header.
  test "escapes the calendar's name in the markup and keeps line breaks out of the subject" do
    assert %{html_body: html} =
             CalendarUnreadable.render(@user, @integration, %{
               name: "<b>x</b>",
               takes_bookings?: true
             })

    refute html =~ "<b>x</b>"

    email =
      CalendarUnreadable.render(@user, @integration, %{@team | name: "Team\r\nBcc: x@example.com"})

    assert Delivery.sanitise_headers(email).subject ==
             "Your booking page offers no times: “Team Bcc: x@example.com” cannot be read"
  end

  test "goes to the owner, in their language" do
    user = insert(:user, locale: "de")

    assert {:ok, _result} =
             IntegrationEmails.send_calendar_unreadable_notification(user, @integration, @team)

    assert_received {:email, email}
    assert [{_name, address}] = email.to
    assert address == user.email
    assert email.subject =~ "Team"
    refute email.subject =~ "Your booking page"
  end
end
