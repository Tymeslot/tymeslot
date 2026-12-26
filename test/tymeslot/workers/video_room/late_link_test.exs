defmodule Tymeslot.Workers.VideoRoom.LateLinkTest do
  @moduledoc """
  A meeting announced before its video room existed: whoever was told about it
  without a link is emailed the link once the room is made, whichever way it
  is made, and once only. A meeting announced with its link sends no second
  email.

  The emails are the real ones, sent by the jobs the code under test queued.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :video
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.WorkerTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Emails.EmailService
  alias Tymeslot.EmailServiceMock
  alias Tymeslot.Infrastructure.CircuitBreakerSupervisor
  alias Tymeslot.Integrations.Video.Reconnect
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Notifications.Events
  alias Tymeslot.Notifications.Events.Seats
  alias Tymeslot.Notifications.Orchestrator
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.VideoRoom.Announcement
  alias Tymeslot.Workers.VideoRoomRecoveryScanWorker
  alias Tymeslot.Workers.VideoRoomWorker

  setup :verify_on_exit!

  @room "https://test.mirotalk.com/join/test-room-123"
  @link_subject "Your video link"

  setup do
    with_scoped_config(:tymeslot, :email_service_module, EmailService)
    :ok
  end

  describe "a booking announced without a link" do
    setup do
      scenario = setup_video_scenario()
      {:ok, [guest]} = Guests.create_for_meeting(scenario.meeting.id, ["guest@example.com"])
      Map.put(scenario, :guest, guest)
    end

    test "is followed by the link when recovery gets the room", %{meeting: meeting} do
      provider_down()
      assert {:snooze, _seconds} = run_room_job(meeting, true, attempt: 5)

      confirmations = deliver_emails()
      assert Map.has_key?(confirmations, meeting.attendee_email)
      assert Map.has_key?(confirmations, "guest@example.com")
      refute confirmations[meeting.attendee_email].text_body =~ @room

      expect_mirotalk_success()
      assert :ok = run_room_job(meeting, true, attempt: 6)

      links = deliver_emails()

      assert Enum.sort(Map.keys(links)) ==
               Enum.sort([meeting.attendee_email, "guest@example.com"])

      attendee = links[meeting.attendee_email]
      guest = links["guest@example.com"]
      assert attendee.subject =~ @link_subject
      assert guest.subject =~ @link_subject

      # The booker's link names them in the room, so the guest gets the shared one.
      assert attendee.text_body =~ "#{@room}?token=abc"
      assert guest.text_body =~ @room
      refute guest.text_body =~ "token=abc"

      # A revision the calendar clients have not seen, or they ignore it.
      assert ics(confirmations[meeting.attendee_email]) =~ "SEQUENCE:0"
      assert ics(attendee) =~ "SEQUENCE:1"
      assert ics(attendee) =~ @room

      # Nothing is owed any more, so a later run sends nothing.
      refute Repo.reload!(meeting).announced_without_link_at
      assert :ok = run_room_job(meeting, true, attempt: 7)
      assert deliver_emails() == %{}
    end

    test "is followed by the link when its integration is reconnected",
         %{meeting: meeting, integration: integration} do
      integration |> Changeset.change(needs_reauth: true) |> Repo.update!()

      assert {:discard, _reason} = run_room_job(meeting, true, attempt: 1)
      assert Map.has_key?(deliver_emails(), meeting.attendee_email)

      Repo.delete_all(Oban.Job)
      assert {:ok, _updated} = Reconnect.save(Repo.reload!(integration), %{name: "Reconnected"})
      assert [%{args: %{"announce" => false} = args}] = all_enqueued(worker: VideoRoomWorker)

      expect_mirotalk_success()
      assert :ok = perform_job(VideoRoomWorker, args)

      links = deliver_emails()
      assert links[meeting.attendee_email].text_body =~ @room
      assert links["guest@example.com"].text_body =~ @room
    end

    test "is followed by the link when the daily scan gets the room", %{meeting: meeting} do
      provider_down()
      assert {:snooze, _seconds} = run_room_job(meeting, true, attempt: 5)
      deliver_emails()

      Repo.delete_all(Oban.Job)
      assert :ok = perform_job(VideoRoomRecoveryScanWorker, %{})
      assert [%{args: args}] = all_enqueued(worker: VideoRoomWorker)

      expect_mirotalk_success()
      assert :ok = perform_job(VideoRoomWorker, args)

      assert deliver_emails()[meeting.attendee_email].subject =~ @link_subject
    end

    test "skips a guest who declined", %{meeting: meeting, guest: guest} do
      provider_down()
      assert {:snooze, _seconds} = run_room_job(meeting, true, attempt: 5)
      deliver_emails()
      guest |> Repo.reload!() |> Changeset.change(status: :declined) |> Repo.update!()

      expect_mirotalk_success()
      assert :ok = run_room_job(meeting, true, attempt: 6)

      assert Map.keys(deliver_emails()) == [meeting.attendee_email]
    end

    test "gets the link in a confirmation still waiting to be sent, not in a second email",
         %{meeting: meeting} do
      provider_down()
      assert {:snooze, _seconds} = run_room_job(meeting, true, attempt: 5)

      expect_mirotalk_success()
      assert :ok = run_room_job(meeting, true, attempt: 6)

      # The link's job runs first, while the confirmation is still queued.
      assert [link_job] = link_jobs()
      assert :ok = perform_job(EmailWorker, link_job.args)
      assert received_emails() == %{}
    end

    test "gets the link after a confirmation that was being sent as the room came",
         %{meeting: meeting} do
      provider_down()
      assert {:snooze, _seconds} = run_room_job(meeting, true, attempt: 5)

      # The confirmation has read the meeting and is on its way, unstamped.
      assert [confirmation] = confirmation_jobs()
      start_job(confirmation)

      expect_mirotalk_success()
      assert :ok = run_room_job(meeting, true, attempt: 6)

      assert [link_job] = link_jobs()
      assert {:snooze, _seconds} = EmailWorker.perform(%{link_job | attempt: 1})
      assert received_emails() == %{}

      # It arrives without the link, and only then is it known whom it told.
      meeting |> Repo.reload!() |> Changeset.change(attendee_email_sent: true) |> Repo.update!()
      confirmation |> Changeset.change(state: "completed") |> Repo.update!()

      assert :ok = EmailWorker.perform(%{link_job | attempt: 2})
      assert received_emails()[meeting.attendee_email].subject =~ @link_subject
    end

    test "waits out an email provider's outage in full after waiting for the confirmation",
         %{meeting: meeting} do
      provider_down()
      assert {:snooze, _seconds} = run_room_job(meeting, true, attempt: 5)
      assert [confirmation] = confirmation_jobs()
      start_job(confirmation)

      expect_mirotalk_success()
      assert :ok = run_room_job(meeting, true, attempt: 6)
      assert [link_job] = link_jobs()

      # As many waits as an outage may take in all.
      link_job =
        Enum.reduce(1..12, link_job, fn _wait, job ->
          assert {:snooze, _seconds} = EmailWorker.perform(%{job | attempt: 1})
          record_snooze(job)
        end)

      meeting |> Repo.reload!() |> Changeset.change(attendee_email_sent: true) |> Repo.update!()
      confirmation |> Changeset.change(state: "completed") |> Repo.update!()

      with_scoped_config(:tymeslot, :email_service_module, EmailServiceMock)

      expect(EmailServiceMock, :send_video_link_to_attendee, fn _email, _details ->
        {:error, :circuit_open}
      end)

      assert {:snooze, seconds} = EmailWorker.perform(%{link_job | attempt: 1})
      assert seconds >= CircuitBreakerSupervisor.email_breaker_recovery_seconds()
    end

    test "is not held up by an email job that died with its node", %{meeting: meeting} do
      provider_down()
      assert {:snooze, _seconds} = run_room_job(meeting, true, attempt: 5)
      assert [confirmation] = confirmation_jobs()
      deliver_emails()
      expect_mirotalk_success()
      assert :ok = run_room_job(meeting, true, attempt: 6)

      start_job(confirmation, hours_ago: 2)
      assert [link_job] = link_jobs()
      waited_since = DateTime.add(DateTime.utc_now(), -1, :hour)

      assert :ok = EmailWorker.perform(%{link_job | attempt: 1, inserted_at: waited_since})
      assert received_emails()[meeting.attendee_email].subject =~ @link_subject
    end

    test "sends nothing once the meeting is cancelled", %{meeting: meeting} do
      provider_down()
      assert {:snooze, _seconds} = run_room_job(meeting, true, attempt: 5)
      deliver_emails()
      expect_mirotalk_success()
      assert :ok = run_room_job(meeting, true, attempt: 6)

      meeting |> Repo.reload!() |> Changeset.change(status: :cancelled) |> Repo.update!()

      assert [link_job] = link_jobs()
      assert {:discard, "Meeting not confirmed"} = perform_job(EmailWorker, link_job.args)
      assert received_emails() == %{}
    end

    test "writes only to whoever was missed on a retry", %{meeting: meeting} do
      provider_down()
      assert {:snooze, _seconds} = run_room_job(meeting, true, attempt: 5)
      deliver_emails()
      expect_mirotalk_success()
      assert :ok = run_room_job(meeting, true, attempt: 6)

      with_scoped_config(:tymeslot, :email_service_module, EmailServiceMock)

      expect(EmailServiceMock, :send_video_link_to_attendee, 1, fn _email, _details ->
        {:ok, :sent}
      end)

      expect(EmailServiceMock, :send_guest_video_link, fn _email, _details ->
        {:error, :timeout}
      end)

      expect(EmailServiceMock, :send_guest_video_link, fn _email, _details -> {:ok, :sent} end)

      assert [job] = link_jobs()
      assert {:snooze, _seconds} = EmailWorker.perform(%{job | attempt: 1})
      assert :ok = EmailWorker.perform(%{job | attempt: 2})
    end
  end

  test "a booking confirmed with its link gets no second email" do
    %{meeting: meeting} = setup_video_scenario()
    expect_mirotalk_success()

    assert :ok = run_room_job(meeting, true, attempt: 1)

    refute Repo.reload!(meeting).announced_without_link_at
    assert link_jobs() == []
    emails = deliver_emails()
    assert emails[meeting.attendee_email].subject =~ "Appointment Confirmed"
    assert emails[meeting.attendee_email].text_body =~ @room
  end

  test "a session of a series, told its link comes with the reminder, gets no email" do
    %{meeting: meeting, user: user} = setup_video_scenario()
    series = insert(:booking_series, organizer_user: user)

    meeting = meeting |> Changeset.change(series_id: series.id) |> Repo.update!()
    Events.meeting_created_deferred(meeting, emails: false)

    expect_mirotalk_success()
    assert :ok = run_room_job(meeting, false, attempt: 1)

    assert Repo.reload!(meeting).video_room_id
    assert link_jobs() == []
  end

  describe "a move announced without a link" do
    test "is followed by the link when the room comes" do
      %{meeting: meeting} = setup_video_scenario()
      args = reschedule_args(meeting)

      # Confirmed at its earlier time, as any booking being moved has been.
      meeting |> Changeset.change(attendee_email_sent: true) |> Repo.update!()

      provider_down()
      assert {:snooze, _seconds} = perform_job(VideoRoomWorker, args, attempt: 5)
      refute deliver_emails()[meeting.attendee_email].text_body =~ @room

      expect_mirotalk_success()
      assert :ok = perform_job(VideoRoomWorker, args, attempt: 6)

      links = deliver_emails()
      assert Map.keys(links) == [meeting.attendee_email]
      assert links[meeting.attendee_email].subject =~ @link_subject
    end

    test "still to be told of the host's approval, is followed by the link" do
      %{meeting: meeting} = setup_video_scenario()

      meeting =
        meeting
        |> Changeset.change(
          attendee_email_sent: true,
          first_announced_at: DateTime.utc_now(:second)
        )
        |> Repo.update!()

      assert {:ok, _scheduled} = Orchestrator.send_reapproval_notifications(meeting)
      refute deliver_emails()[meeting.attendee_email].text_body =~ @room

      expect_mirotalk_success()
      assert :ok = run_room_job(meeting, true, attempt: 1)

      assert deliver_emails()[meeting.attendee_email].subject =~ @link_subject
    end
  end

  describe "a group meeting" do
    setup do
      %{user: user, integration: integration} = setup_video_scenario()

      start_time = DateTime.add(DateTime.utc_now(:second), 3, :day)

      meeting =
        insert(:group_meeting,
          capacity: 5,
          start_time: start_time,
          end_time: DateTime.add(start_time, 1, :hour),
          organizer_user_id: user.id,
          organizer_email: user.email,
          video_integration_id: integration.id
        )

      %{user: user, meeting: meeting}
    end

    test "sends the link to every seat told without it, and its guests",
         %{user: user, meeting: meeting} do
      first = insert(:participant, meeting: meeting)
      second = insert(:participant, meeting: meeting)
      series = insert(:booking_series, organizer_user: user)

      with_series =
        insert(:participant,
          meeting: meeting,
          series_id: series.id,
          confirmation_sent_at: DateTime.utc_now(:second)
        )

      {:ok, [_guest]} =
        Guests.create_for_participant(meeting.id, second.id, ["guest@example.com"])

      {:ok, [series_guest]} =
        Guests.create_for_participant(meeting.id, with_series.id, ["series-guest@test.com"])

      series_guest
      |> Changeset.change(confirmation_sent_at: DateTime.utc_now(:second))
      |> Repo.update!()

      provider_down()
      assert {:snooze, _seconds} = run_room_job(meeting, true, attempt: 5)
      deliver_emails()

      expect_mirotalk_group_success()
      assert :ok = run_room_job(meeting, true, attempt: 6)

      links = link_emails()

      assert Enum.sort(Map.keys(links)) ==
               Enum.sort([first.email, second.email, "guest@example.com"])

      refute Map.has_key?(links, with_series.email)
      assert links[first.email].text_body =~ @room
      assert ics(links[first.email]) =~ "SEQUENCE:1"
    end

    test "sends it to a seat booked while the first seat's confirmation waits for the room",
         %{meeting: meeting} do
      first = insert(:participant, meeting: meeting)
      second = insert(:participant, meeting: meeting)

      assert {{:ok, _scheduled}, _pending} =
               Seats.seat_booked_deferred(meeting, second, integrations: false)

      deliver_emails()

      expect_mirotalk_group_success()
      assert :ok = run_room_job(meeting, true, attempt: 1)

      # The first seat's confirmation, released just now, carries the link.
      assert [link_job] = link_jobs()
      assert :ok = perform_job(EmailWorker, link_job.args)
      assert Map.keys(received_emails()) == [second.email]

      assert deliver_emails()[first.email].text_body =~ @room
    end

    test "sends it to a seat moved onto a time whose room is not made yet",
         %{user: user, meeting: meeting} do
      old_meeting =
        insert(:group_meeting,
          organizer_user_id: user.id,
          organizer_email: user.email,
          start_time: DateTime.add(meeting.start_time, 1, :day),
          end_time: DateTime.add(meeting.end_time, 1, :day)
        )

      old_seat =
        insert(:participant, meeting: old_meeting, cancelled_at: DateTime.utc_now(:second))

      seat = insert(:participant, meeting: meeting, email: old_seat.email)

      assert {:ok, _scheduled} = Seats.seat_rescheduled(meeting, seat, old_meeting, old_seat)
      refute deliver_emails()[seat.email].text_body =~ @room

      expect_mirotalk_group_success()
      assert :ok = run_room_job(meeting, false, attempt: 1)

      links = link_emails()
      assert Map.keys(links) == [seat.email]
      assert links[seat.email].text_body =~ @room
    end
  end

  defp provider_down do
    stub(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
      {:error, %Mint.TransportError{reason: :econnrefused}}
    end)
  end

  defp run_room_job(meeting, announce, opts),
    do: perform_job(VideoRoomWorker, %{"meeting_id" => meeting.id, "announce" => announce}, opts)

  defp reschedule_args(%MeetingSchema{} = meeting) do
    original = %MeetingSchema{
      meeting
      | start_time: DateTime.add(meeting.start_time, -1, :day),
        end_time: DateTime.add(meeting.end_time, -1, :day)
    }

    {:ok, current} = MeetingQueries.get_meeting(meeting.id)

    current
    |> Announcement.rescheduled(original)
    |> Announcement.to_args()
    |> Map.put("meeting_id", meeting.id)
  end

  defp link_jobs,
    do: all_enqueued(worker: EmailWorker, args: %{"action" => "send_video_link_emails"})

  defp confirmation_jobs,
    do: all_enqueued(worker: EmailWorker, args: %{"action" => "send_confirmation_emails"})

  # Marks the job as running since `hours_ago`, as another node's queue would.
  defp start_job(job, opts \\ []) do
    started = DateTime.add(DateTime.utc_now(), -Keyword.get(opts, :hours_ago, 1), :hour)

    job
    |> Repo.reload!()
    |> Changeset.change(state: "executing", attempted_at: started)
    |> Repo.update!()
  end

  # What Oban records on a job whose run ended in a snooze.
  defp record_snooze(job) do
    job = Repo.reload!(job)

    job
    |> Changeset.change(meta: Map.update(job.meta, "snoozed", 1, &(&1 + 1)))
    |> Repo.update!()
  end

  # Runs the queued email jobs and answers what they sent to anybody but the
  # host, by recipient.
  defp deliver_emails do
    Oban.drain_queue(queue: :emails)
    received_emails()
  end

  defp link_emails,
    do: Map.filter(deliver_emails(), fn {_to, email} -> email.subject =~ @link_subject end)

  defp received_emails(received \\ %{}) do
    receive do
      {:email, %{to: [{_name, address}]} = email} ->
        received =
          if address =~ "@test.com" or address == "guest@example.com",
            do: Map.put(received, address, email),
            else: received

        received_emails(received)
    after
      0 -> received
    end
  end

  defp ics(email) do
    assert [attachment] = Enum.filter(email.attachments, &(&1.content_type == "text/calendar"))
    String.replace(attachment.data, "\r\n ", "")
  end
end
