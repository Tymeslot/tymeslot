defmodule Tymeslot.Workers.VideoSyncDeletedRoomTest do
  @moduledoc """
  A booking whose video room the host deleted at its provider: the next move
  of the booking finds it gone, and the booking gets a new room whose link
  reaches the people holding the dead one, once.

  The emails are the real ones, sent by the jobs the code under test queued.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :video
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.MeetingTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.Emails.EmailService
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Video
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.VideoRoomWorker
  alias Tymeslot.Workers.VideoSyncWorker
  alias Tymeslot.ZoomOAuthHelperMock

  @old_link "https://zoom.us/j/111"
  @new_link "https://zoom.us/j/222"

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()
    TestMocks.stub_no_calendar_events()
    with_scoped_config(:tymeslot, :email_service_module, EmailService)
    stub(ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

    %{user: user} = create_always_bookable_profile()
    integration = insert(:zoom_video_integration, user: user)

    meeting = insert_meeting_for_user(user, room(integration))
    {:ok, [guest]} = Guests.create_for_meeting(meeting.id, ["guest@example.com"])

    guest
    |> Changeset.change(confirmation_sent_at: DateTime.utc_now(:second))
    |> Repo.update!()

    %{user: user, integration: integration, meeting: meeting}
  end

  test "a rescheduled booking gets a new room, and its people one email with the link",
       %{meeting: meeting} do
    assert {:ok, moved} = reschedule(meeting, 2)
    rescheduled = deliver_emails()
    assert [_told] = rescheduled[meeting.attendee_email]

    expect_update_not_found()
    assert :ok = sync(meeting)

    # Nothing shows the dead link while the new room is made.
    cleared = Repo.reload!(meeting)
    refute cleared.video_room_id
    refute cleared.meeting_url
    refute cleared.attendee_video_url
    refute cleared.location
    assert_enqueued(worker: CalendarEventWorker, args: %{"meeting_id" => meeting.id})

    Repo.delete_all(Oban.Job)
    expect_zoom_create()

    assert :ok =
             perform_job(VideoRoomWorker, %{"meeting_id" => meeting.id, "announce" => false})

    replaced = Repo.reload!(meeting)
    assert replaced.video_room_id == "222"
    assert replaced.meeting_url == @new_link
    assert replaced.location == @new_link
    assert replaced.start_time == moved.start_time
    assert replaced.ical_sequence == moved.ical_sequence + 1
    assert_enqueued(worker: CalendarEventWorker, args: %{"meeting_id" => meeting.id})

    emails = deliver_emails()

    assert Enum.sort(Map.keys(emails)) ==
             Enum.sort([meeting.attendee_email, "guest@example.com"])

    for address <- [meeting.attendee_email, "guest@example.com"] do
      assert [email] = emails[address]
      assert email.subject =~ "New video link"
      assert email.text_body =~ "no longer works"
      assert email.text_body =~ @new_link
      refute email.text_body =~ @old_link
      refute email.text_body =~ "wasn't ready earlier"
    end
  end

  test "the update's answer queues the new room", %{meeting: meeting} do
    expect_update_not_found()
    assert :ok = sync(meeting)

    assert [%{args: %{"announce" => false}}] =
             all_enqueued(worker: VideoRoomWorker, args: %{"meeting_id" => meeting.id})
  end

  test "a newer room is kept when the one asked about is gone", %{meeting: meeting} do
    expect(HTTPClientMock, :request, fn :patch, _url, _body, _headers, _opts ->
      meeting
      |> Changeset.change(video_room_id: "333", meeting_url: "https://zoom.us/j/333")
      |> Repo.update!()

      not_found()
    end)

    assert :ok = sync(meeting)

    assert %{video_room_id: "333", meeting_url: "https://zoom.us/j/333"} = Repo.reload!(meeting)
    refute_enqueued(worker: VideoRoomWorker)
  end

  # A provider can answer "not found" for a moment about a room it just made.
  test "a room only just made is asked about again before it is given up", %{meeting: meeting} do
    meeting
    |> Changeset.change(video_room_created_at: DateTime.utc_now(:second))
    |> Repo.update!()

    expect_update_not_found()
    assert {:error, :meeting_not_found} = sync(meeting)

    assert Repo.reload!(meeting).video_room_id == "111"
    refute_enqueued(worker: VideoRoomWorker)
  end

  test "a booking under way still gets a new room, one that is over does not", ctx do
    under_way = at(ctx.meeting, -600, 1200)
    expect_update_not_found()
    assert :ok = sync(under_way)
    assert_enqueued(worker: VideoRoomWorker, args: %{"meeting_id" => under_way.id})

    over = ctx.user |> insert_meeting_for_user(room(ctx.integration)) |> at(-3600, -600)
    expect_update_not_found()
    assert :ok = sync(over)
    assert Repo.reload!(over).video_room_id == "111"
    refute_enqueued(worker: VideoRoomWorker, args: %{"meeting_id" => over.id})
  end

  test "a seat booked with a series, which has the old link by now, is sent the new one", ctx do
    start_time = DateTime.add(DateTime.utc_now(:second), 5, :day)

    session =
      insert(
        :group_meeting,
        Map.merge(room(ctx.integration), %{
          capacity: 5,
          start_time: start_time,
          end_time: DateTime.add(start_time, 3600),
          organizer_user_id: ctx.user.id,
          organizer_email: ctx.user.email
        })
      )

    series = insert(:booking_series, organizer_user: ctx.user)
    seat = insert(:participant, meeting: session, series_id: series.id)

    expect_update_not_found()
    assert :ok = sync(session)
    expect_zoom_create()

    assert :ok =
             perform_job(VideoRoomWorker, %{"meeting_id" => session.id, "announce" => false})

    assert [email] = deliver_emails()[seat.email]
    assert email.subject =~ "New video link"
    assert email.text_body =~ @new_link
  end

  describe "a booking whose integration was disconnected" do
    setup %{user: user, integration: integration, meeting: meeting} do
      assert {:ok, :deleted} = Video.delete_integration(user.id, integration.id)
      insert(:zoom_video_integration, user: user)
      Repo.delete_all(Oban.Job)
      %{meeting: Repo.reload!(meeting)}
    end

    # The account connected since says nothing about a room made on another.
    test "keeps its room, and the host alone is asked to look at it", %{meeting: meeting} do
      refute meeting.video_integration_id
      expect_update_not_found()
      assert :ok = sync(meeting)

      kept = Repo.reload!(meeting)
      assert kept.video_room_id == "111"
      assert kept.meeting_url == @old_link
      refute_enqueued(worker: VideoRoomWorker)

      emails = deliver_emails(with_scheduled: true)
      assert Map.keys(emails) == [meeting.organizer_email]
      assert [email] = emails[meeting.organizer_email]
      assert email.subject =~ "Check the video link of"
      assert email.text_body =~ "on the Zoom account you have connected"
      assert email.text_body =~ "meeting=#{meeting.id}"
    end

    test "asks the host once about moves that follow one another, and again about a later one",
         %{meeting: meeting} do
      expect(HTTPClientMock, :request, 3, fn :patch, _url, _body, _headers, _opts ->
        not_found()
      end)

      assert :ok = sync(meeting)
      assert :ok = sync(meeting)
      assert [_once] = host_jobs()
      assert [_email] = deliver_emails(with_scheduled: true)[meeting.organizer_email]

      assert :ok = sync(meeting)
      assert [_again] = host_jobs()
    end

    test "drops the email once the booking is called off", %{meeting: meeting} do
      expect_update_not_found()
      assert :ok = sync(meeting)
      meeting |> Changeset.change(status: :cancelled) |> Repo.update!()

      assert [job] = host_jobs()

      assert {:discard, "No video room needs a look any more"} =
               perform_job(EmailWorker, job.args)

      assert received_emails() == %{}
    end
  end

  defp room(integration) do
    %{
      video_integration_id: integration.id,
      video_provider: "zoom",
      video_room_id: "111",
      video_room_enabled: true,
      video_room_created_at: DateTime.add(DateTime.utc_now(:second), -1, :day),
      meeting_url: @old_link,
      organizer_video_url: @old_link,
      attendee_video_url: @old_link,
      location: @old_link,
      attendee_email_sent: true
    }
  end

  defp at(meeting, start_offset, end_offset) do
    now = DateTime.utc_now(:second)

    meeting
    |> Changeset.change(
      start_time: DateTime.add(now, start_offset),
      end_time: DateTime.add(now, end_offset)
    )
    |> Repo.update!()
  end

  defp reschedule(meeting, days) do
    Reschedule.execute(
      meeting.uid,
      %{
        date: Date.to_string(Date.add(Date.utc_today(), days)),
        time: "2:00 PM",
        duration: "60min",
        user_timezone: "America/New_York"
      },
      meeting.organizer_user_id
    )
  end

  defp sync(meeting),
    do: perform_job(VideoSyncWorker, %{"meeting_id" => meeting.id, "action" => "update"})

  defp expect_update_not_found do
    expect(HTTPClientMock, :request, fn :patch, url, _body, _headers, _opts ->
      assert url =~ "/meetings/111"
      not_found()
    end)
  end

  defp not_found do
    body = Jason.encode!(%{"code" => 3001, "message" => "Meeting does not exist: 111."})
    {:ok, %Req.Response{status: 404, body: body}}
  end

  # Zoom makes meeting 222, which Tymeslot then reads back.
  defp expect_zoom_create do
    expect(HTTPClientMock, :request, 2, fn
      :post, _url, _body, _headers, _opts ->
        body = Jason.encode!(%{"id" => 222, "join_url" => @new_link})
        {:ok, %Req.Response{status: 201, body: body}}

      :get, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 200, body: Jason.encode!(%{"id" => 222})}}
    end)
  end

  defp host_jobs,
    do: all_enqueued(worker: EmailWorker, args: %{"action" => "send_video_room_out_of_reach"})

  # Runs the queued email jobs and answers what they sent, by recipient.
  defp deliver_emails(opts \\ []) do
    Oban.drain_queue([queue: :emails] ++ opts)
    received_emails()
  end

  defp received_emails(received \\ %{}) do
    receive do
      {:email, %{to: [{_name, address}]} = email} ->
        received_emails(Map.update(received, address, [email], &(&1 ++ [email])))
    after
      0 -> received
    end
  end
end
