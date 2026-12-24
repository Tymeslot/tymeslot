defmodule TymeslotWeb.GuestCalendarLinksJourneyTest do
  @moduledoc """
  A guest adds the meeting to their calendar from the links in their own
  emails: from the booking through the email job to the link the guest opens,
  for the invitation and for a reschedule.
  """

  use TymeslotWeb.ConnCase, async: true

  @moduletag :controllers
  @moduletag :bookings
  @moduletag :emails
  @moduletag :integration

  use Oban.Testing, repo: Tymeslot.Repo

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Bookings.Create
  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.EmailWorker
  alias TymeslotWeb.Endpoint

  setup :verify_on_exit!

  setup do
    TestMocks.setup_calendar_mocks()

    stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end ->
      {:ok, []}
    end)

    with_scoped_config(:tymeslot, :email_service_module, Tymeslot.Emails.EmailService)

    user = insert(:user, email: "host-guest-calendar-links@example.com", name: "Host")

    profile =
      insert(:profile, user: user, username: "guestlinkhost", timezone: "America/New_York")

    _schedule = open_schedule_for(profile)

    meeting_type =
      insert(:meeting_type,
        user: user,
        name: "Intro",
        duration_minutes: 30,
        is_active: true,
        allow_guests: true
      )

    params = %{
      date: Date.add(Date.utc_today(), 1),
      time: "14:00",
      duration: "30min",
      user_timezone: "America/New_York",
      organizer_user_id: user.id,
      meeting_type_id: meeting_type.id,
      guest_emails: ["greg@example.com"]
    }

    form = %{
      "name" => "Bea Booker",
      "email" => "bea@example.com",
      "message" => "Private to the host"
    }

    assert {:ok, meeting} = Create.execute(params, form)
    %{user: user, meeting: meeting}
  end

  test "the invitation's links add the entry it attaches", %{conn: conn, meeting: meeting} do
    assert :ok =
             perform_job(EmailWorker, %{
               "action" => "send_confirmation_emails",
               "meeting_id" => meeting.id
             })

    email = delivered_to_guest()
    assert email.html_body =~ "Add it to your calendar"
    assert email.text_body =~ "ADD IT TO YOUR CALENDAR:"

    assert_links_add_attached_entry(conn, email, meeting)
  end

  test "a reschedule's links add the new time", %{conn: conn, user: user, meeting: meeting} do
    new_time = %{
      date: Date.to_iso8601(Date.add(Date.utc_today(), 2)),
      time: "15:00",
      duration: "30min",
      user_timezone: "America/New_York"
    }

    assert {:ok, moved} = Reschedule.execute(meeting.uid, new_time, user.id)
    refute moved.start_time == meeting.start_time

    [job] = all_enqueued(worker: EmailWorker, args: %{"action" => "send_reschedule_emails"})
    assert :ok = perform_job(EmailWorker, job.args)

    email = delivered_to_guest()
    assert email.html_body =~ "Add the new time to your calendar"
    assert email.text_body =~ "ADD THE NEW TIME TO YOUR CALENDAR:"

    assert_links_add_attached_entry(conn, email, moved)
  end

  defp delivered_to_guest do
    assert_received {:email, email}

    if email.to == [{"greg@example.com", "greg@example.com"}],
      do: email,
      else: delivered_to_guest()
  end

  # Follows both links as the guest would, from the email's own text.
  defp assert_links_add_attached_entry(conn, email, meeting) do
    # The booker's uid lets its holder cancel the booking.
    refute email.html_body =~ meeting.uid
    refute email.text_body =~ meeting.uid

    start = Calendar.strftime(meeting.start_time, "%Y%m%dT%H%M%SZ")

    downloaded = conn |> get(link_path(email, "calendar.ics")) |> response(200)
    assert_attached_entry(downloaded, email)
    assert "DTSTART:#{start}" in lines(downloaded)

    google = conn |> get(link_path(email, "google-calendar")) |> redirected_to(302)
    assert URI.decode_query(URI.parse(google).query)["dates"] =~ start

    for entry <- [downloaded, google] do
      refute entry =~ meeting.uid
      refute entry =~ "bea@example.com"
      refute URI.decode_www_form(entry) =~ "Private to the host"
    end
  end

  defp link_path(email, action) do
    base = Regex.escape(Endpoint.url())
    [url] = Regex.run(~r"#{base}/guest/[^/\s]+/#{Regex.escape(action)}", email.text_body)
    assert email.html_body =~ url
    URI.parse(url).path
  end

  defp assert_attached_entry(downloaded, email) do
    [attached] = Enum.filter(email.attachments, &(&1.content_type == "text/calendar"))
    assert "BEGIN:VEVENT" in lines(downloaded)
    assert entry_lines(downloaded) == entry_lines(attached.data)
  end

  defp lines(ics), do: String.split(ics, "\r\n")

  # An emailed file also carries the method and revision a mail client reads,
  # and each file is stamped with the moment it was written.
  defp entry_lines(ics),
    do: Enum.reject(lines(ics), &String.starts_with?(&1, ["METHOD:", "SEQUENCE:", "DTSTAMP:"]))
end
