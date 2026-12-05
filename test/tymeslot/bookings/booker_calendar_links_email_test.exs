defmodule Tymeslot.Bookings.BookerCalendarLinksEmailTest do
  @moduledoc """
  A booking's confirmation email gives the booker links to add the meeting to
  their calendar, beside the attached file: the file itself and Google
  Calendar's prefilled form. Walked from the booking through the email job to
  the delivered emails; the host's copy carries neither. A reschedule's email
  links the booker to the same entries, to add the new time.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :bookings
  @moduletag :emails
  @moduletag :integration
  @moduletag sync: :app_env

  use Oban.Testing, repo: Tymeslot.Repo

  import Mox
  import Tymeslot.AvailabilityTestHelpers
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

    Application.put_env(:tymeslot, :email_service_module, Tymeslot.Emails.EmailService)

    on_exit(fn ->
      Application.put_env(:tymeslot, :email_service_module, Tymeslot.EmailServiceMock)
    end)

    user = insert(:user, email: "host@example.com", name: "Host")
    profile = insert(:profile, user: user, username: "linkhost", timezone: "America/New_York")
    _schedule = open_schedule_for(profile)

    meeting_type =
      insert(:meeting_type, user: user, name: "Intro", duration_minutes: 30, is_active: true)

    %{user: user, profile: profile, meeting_type: meeting_type}
  end

  defp book(user, meeting_type) do
    params = %{
      date: Date.add(Date.utc_today(), 1),
      time: "14:00",
      duration: "30min",
      user_timezone: "America/New_York",
      organizer_user_id: user.id,
      meeting_type_id: meeting_type.id
    }

    form = %{"name" => "Bea Booker", "email" => "bea@example.com", "message" => ""}

    assert {:ok, meeting} = Create.execute(params, form)
    meeting
  end

  # The booker's and the host's copies of the email just delivered.
  defp delivered_pair do
    assert_received {:email, one}
    assert_received {:email, other}

    {[booker], [host]} =
      Enum.split_with([one, other], &(&1.to == [{"Bea Booker", "bea@example.com"}]))

    assert [{_name, "host@example.com"}] = host.to
    {booker, host}
  end

  test "links the booker to the meeting's calendar file and Google Calendar, and the host to neither",
       %{user: user, profile: profile, meeting_type: meeting_type} do
    meeting = book(user, meeting_type)

    assert :ok =
             perform_job(EmailWorker, %{
               "action" => "send_confirmation_emails",
               "meeting_id" => meeting.id
             })

    {booker, host} = delivered_pair()

    entry = "#{Endpoint.url()}/#{profile.username}/meeting/#{meeting.uid}"

    for body <- [booker.html_body, booker.text_body] do
      assert body =~ "#{entry}/calendar.ics"
      assert body =~ "#{entry}/google-calendar"
    end

    assert booker.html_body =~ "Add it to your calendar"
    assert booker.text_body =~ "ADD IT TO YOUR CALENDAR:"

    for body <- [host.html_body, host.text_body] do
      refute body =~ "/google-calendar"
      refute body =~ "/calendar.ics"
    end
  end

  test "a reschedule's email links the booker to the meeting's entries, to add the new time",
       %{user: user, profile: profile, meeting_type: meeting_type} do
    meeting = book(user, meeting_type)

    new_time = %{
      date: Date.to_iso8601(Date.add(Date.utc_today(), 2)),
      time: "15:00",
      duration: "30min",
      user_timezone: "America/New_York"
    }

    assert {:ok, _rescheduled} = Reschedule.execute(meeting.uid, new_time, user.id)

    [job] = all_enqueued(worker: EmailWorker, args: %{"action" => "send_reschedule_emails"})
    assert :ok = perform_job(EmailWorker, job.args)

    {booker, host} = delivered_pair()

    entry = "#{Endpoint.url()}/#{profile.username}/meeting/#{meeting.uid}"

    for body <- [booker.html_body, booker.text_body] do
      assert body =~ "#{entry}/calendar.ics"
      assert body =~ "#{entry}/google-calendar"
    end

    assert booker.html_body =~ "Add the new time to your calendar"
    assert booker.text_body =~ "ADD THE NEW TIME TO YOUR CALENDAR:"

    for body <- [host.html_body, host.text_body] do
      refute body =~ "/google-calendar"
      refute body =~ "/calendar.ics"
    end
  end
end
