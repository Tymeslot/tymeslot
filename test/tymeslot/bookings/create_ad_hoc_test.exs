defmodule Tymeslot.Bookings.CreateAdHocTest do
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Ecto.UUID
  alias Tymeslot.Bookings.CreateAdHoc
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.Workers.VideoRoomWorker
  alias TymeslotWeb.Endpoint

  @moduletag :bookings

  describe "execute/1" do
    setup do
      user = insert(:user)
      profile = insert(:profile, user: user, username: "adhoc-host", full_name: "Ada Host")

      base_params = %{
        title: "Quick sync",
        start_time: DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.truncate(:second),
        end_time:
          DateTime.utc_now()
          |> DateTime.add(1, :day)
          |> DateTime.add(2, :hour)
          |> DateTime.truncate(:second),
        attendee_name: "Jane Doe",
        attendee_email: "jane@example.com",
        attendee_timezone: "Europe/Berlin",
        organizer_user_id: user.id,
        calendar_integration_id: nil,
        calendar_path: nil,
        video_integration_id: nil
      }

      %{user: user, profile: profile, base_params: base_params}
    end

    test "creates meeting with nil meeting_type_id", %{base_params: params} do
      assert {:ok, meeting} = CreateAdHoc.execute(params)
      assert %MeetingSchema{} = meeting
      assert meeting.meeting_type_id == nil
      assert meeting.meeting_type == "Quick sync"
      assert meeting.attendee_name == "Jane Doe"
      assert meeting.attendee_email == "jane@example.com"
      assert meeting.status == :confirmed
    end

    test "a meeting the host adds is counted once, ad hoc", %{base_params: params} do
      ref = TelemetryCapture.attach([[:tymeslot, :meeting, :created_by_host]])

      assert {:ok, _meeting} = CreateAdHoc.execute(params)

      assert_received {[:tymeslot, :meeting, :created_by_host], ^ref, %{count: 1}, metadata}
      assert metadata == %{via: :ad_hoc}
      refute_received {[:tymeslot, :meeting, :created_by_host], ^ref, _measurements, _metadata}
    end

    test "a meeting refused is not counted", %{base_params: params} do
      ref = TelemetryCapture.attach([[:tymeslot, :meeting, :created_by_host]])

      assert {:error, _reason} =
               params
               |> Map.put(:organizer_note, String.duplicate("x", 20_000))
               |> CreateAdHoc.execute()

      refute_received {[:tymeslot, :meeting, :created_by_host], ^ref, _measurements, _metadata}
    end

    test "stores the organiser's note trimmed, never as the attendee's message", %{
      base_params: params
    } do
      assert {:ok, meeting} =
               params
               |> Map.put(:organizer_note, "  Agenda: the Q3 roadmap.\n")
               |> CreateAdHoc.execute()

      assert meeting.organizer_note == "Agenda: the Q3 roadmap."
      assert meeting.attendee_message == nil
    end

    test "stores no note for a blank one or none at all", %{base_params: params} do
      assert {:ok, blank} = CreateAdHoc.execute(Map.put(params, :organizer_note, "  \n "))
      assert blank.organizer_note == nil

      later = %{
        params
        | start_time: DateTime.add(params.start_time, 1, :day),
          end_time: DateTime.add(params.end_time, 1, :day)
      }

      assert {:ok, absent} = CreateAdHoc.execute(later)
      assert absent.organizer_note == nil
    end

    test "rejects a note over the length limit and creates no meeting", %{base_params: params} do
      assert {:error, _reason} =
               params
               |> Map.put(:organizer_note, String.duplicate("a", 2001))
               |> CreateAdHoc.execute()

      assert Repo.all(MeetingSchema) == []
    end

    test "populates organizer fields from profile", %{
      base_params: params,
      user: user,
      profile: profile
    } do
      assert {:ok, meeting} = CreateAdHoc.execute(params)
      assert meeting.organizer_user_id == user.id
      assert meeting.organizer_name == profile.full_name
      assert meeting.organizer_email == user.email
    end

    test "names a host who has entered no name by their username", %{
      base_params: params,
      user: user,
      profile: profile
    } do
      user |> Changeset.change(name: nil) |> Repo.update!()
      profile |> Changeset.change(full_name: nil) |> Repo.update!()

      assert {:ok, meeting} = CreateAdHoc.execute(params)
      assert meeting.organizer_name == "adhoc-host"
    end

    test "computes duration from start/end times", %{base_params: params} do
      assert {:ok, meeting} = CreateAdHoc.execute(params)
      assert meeting.duration == 120
    end

    test "generates uid and action URLs", %{base_params: params, profile: profile} do
      assert {:ok, meeting} = CreateAdHoc.execute(params)
      assert {:ok, _uuid} = UUID.cast(meeting.uid)

      base = "#{Endpoint.url()}/#{profile.username}/meeting/#{meeting.uid}"
      assert meeting.view_url == "#{Endpoint.url()}/dashboard/meetings"
      assert meeting.reschedule_url == base <> "/reschedule"
      assert meeting.cancel_url == base <> "/cancel"
    end

    test "schedules calendar event job when calendar_integration_id is set", %{
      base_params: params,
      user: user
    } do
      cal = insert(:calendar_integration, user: user)
      params = %{params | calendar_integration_id: cal.id, calendar_path: "/calendars/main"}
      assert {:ok, meeting} = CreateAdHoc.execute(params)
      assert meeting.calendar_integration_id == cal.id
      assert meeting.calendar_path == "/calendars/main"
      assert_enqueued(worker: Tymeslot.Workers.CalendarEventWorker)
    end

    test "asks for no reminders, rather than leaving the question unanswered", %{
      base_params: params
    } do
      # A nil reminders column means "meeting from before this field existed"
      # to `Notifications.Orchestrator`, which answers it with the legacy
      # default of 30 minutes. The booking's own confirmation says no reminders
      # are scheduled, so one arriving anyway is a contradiction the guest sees.
      assert {:ok, meeting} = CreateAdHoc.execute(params)
      assert meeting.reminders == []

      refute_enqueued(
        worker: Tymeslot.Workers.EmailWorker,
        args: %{"action" => "send_reminder_emails", "meeting_id" => meeting.id}
      )
    end

    test "schedules the reminder emails the host picked", %{base_params: params} do
      params = Map.put(params, :reminders, [%{value: 2, unit: "hours"}])

      assert {:ok, meeting} = CreateAdHoc.execute(params)
      assert meeting.reminders == [%{value: 2, unit: "hours"}]

      assert_enqueued(
        worker: Tymeslot.Workers.EmailWorker,
        args: %{"action" => "send_reminder_emails", "meeting_id" => meeting.id}
      )
    end

    test "stores an explicitly empty reminder list as empty, not unset", %{base_params: params} do
      assert {:ok, meeting} = CreateAdHoc.execute(Map.put(params, :reminders, []))
      assert meeting.reminders == []
    end

    test "stores reminders given with string keys in the normalised shape", %{
      base_params: params
    } do
      params = Map.put(params, :reminders, [%{"value" => "15", "unit" => "minutes"}])

      assert {:ok, meeting} = CreateAdHoc.execute(params)
      assert meeting.reminders == [%{value: 15, unit: "minutes"}]
    end

    # The picker in the calendar's quick add validates each reminder as it is
    # added, but the reminder policy is the domain's to enforce: any other
    # caller reaches the meeting through here.
    for {label, reminders} <- [
          {"more than the maximum",
           [
             %{value: 1, unit: "hours"},
             %{value: 2, unit: "hours"},
             %{value: 3, unit: "hours"},
             %{value: 4, unit: "hours"}
           ]},
          {"the same interval twice", [%{value: 1, unit: "hours"}, %{value: 1, unit: "hours"}]},
          {"one more than a year ahead", [%{value: 400, unit: "days"}]},
          {"a reminder missing its unit", [%{value: 30}]},
          {"a reminder with an unknown unit", [%{value: 30, unit: "fortnights"}]},
          {"something other than a list", %{value: 30, unit: "minutes"}}
        ] do
      @reminders reminders

      test "refuses #{label}, creating no meeting", %{base_params: params, user: user} do
        assert {:error, :invalid_reminders} =
                 CreateAdHoc.execute(Map.put(params, :reminders, @reminders))

        assert Repo.all(from(m in MeetingSchema, where: m.organizer_user_id == ^user.id)) == []
      end
    end

    test "schedules email notifications when no video integration", %{base_params: params} do
      assert {:ok, _meeting} = CreateAdHoc.execute(params)
      assert_enqueued(worker: Tymeslot.Workers.EmailWorker)
    end

    test "sends the guest one email, not a bare invitation beside it",
         %{base_params: params} do
      assert {:ok, meeting} = CreateAdHoc.execute(params)

      # The confirmation is the email: it carries the ICS file, the
      # accept/decline links and the video link, in the guest's language.
      assert_enqueued(
        worker: Tymeslot.Workers.EmailWorker,
        args: %{"action" => "send_confirmation_emails", "meeting_id" => meeting.id}
      )

      refute_enqueued(
        worker: Tymeslot.Workers.EmailWorker,
        args: %{"action" => "send_calendar_invitation"}
      )

      # The notification baseline is untouched, as on every other booking
      # path: nothing seeds it on create, and `LastNotifiedState.to_event/2`
      # reads an empty one as "the people on the event were already invited".
      assert meeting.ical_sequence == 0
      assert meeting.last_notified_state == %{}
    end

    test "schedules video room creation when video_integration_id is set", %{
      base_params: params,
      user: user
    } do
      vi = insert(:video_integration, user: user)
      params = %{params | video_integration_id: vi.id}
      assert {:ok, _meeting} = CreateAdHoc.execute(params)
      assert_enqueued(worker: Tymeslot.Workers.VideoRoomWorker)
    end

    test "invites the attendee without waiting on the video room", %{
      base_params: params,
      user: user
    } do
      vi = insert(:video_integration, user: user)
      params = %{params | video_integration_id: vi.id}

      assert {:ok, meeting} = CreateAdHoc.execute(params)

      # Nothing is mailed from here on the video path: the room is created
      # first so the join link is in the confirmation, and the video worker
      # sends it — falling back to sending without a link if the provider
      # cannot be reached, so the guest is never left with nothing.
      refute_enqueued(
        worker: Tymeslot.Workers.EmailWorker,
        args: %{"action" => "send_calendar_invitation"}
      )

      # The meeting.created fan-out is the one side effect that *is* deferred to
      # the worker, so the booking is not announced from here.
      assert Repo.reload!(meeting).announced_at == nil

      refute_enqueued(
        worker: Tymeslot.Workers.EmailWorker,
        args: %{"action" => "send_confirmation_emails"}
      )
    end

    test "invites the attendee and announces inline when the video room job cannot be enqueued",
         %{base_params: params, user: user} do
      vi = insert(:video_integration, user: user)
      params = %{params | video_integration_id: vi.id}

      # Only the video room insert fails; every other enqueue on this path (the
      # invitation and the confirmation emails) must still reach the queue.
      JobRefusal.refuse_inserts(JobRefusal.worker(VideoRoomWorker), :queue_unavailable)

      assert {:ok, meeting} = CreateAdHoc.execute(params)

      refute_enqueued(worker: Tymeslot.Workers.VideoRoomWorker)

      # With no video job left to send them, the confirmation is enqueued here
      # instead — still one email, still the complete one.
      assert_enqueued(
        worker: Tymeslot.Workers.EmailWorker,
        args: %{"action" => "send_confirmation_emails", "meeting_id" => meeting.id}
      )

      refute_enqueued(
        worker: Tymeslot.Workers.EmailWorker,
        args: %{"action" => "send_calendar_invitation"}
      )

      # No worker is left to raise meeting.created, so the booking is announced
      # here instead.
      assert Repo.reload!(meeting).announced_at

      assert_enqueued(
        worker: Tymeslot.Workers.EmailWorker,
        args: %{"action" => "send_confirmation_emails", "meeting_id" => meeting.id}
      )
    end

    test "attaches guest emails and schedules notifications", %{base_params: params} do
      params =
        Map.put(params, :guest_emails, ["g1@example.com", "g2@example.com"])

      assert {:ok, meeting} = CreateAdHoc.execute(params)

      emails = meeting.id |> Guests.list_for_meeting() |> Enum.map(& &1.email) |> Enum.sort()
      assert emails == ["g1@example.com", "g2@example.com"]

      assert_enqueued(worker: Tymeslot.Workers.EmailWorker)
    end

    test "creates zero guests when guest_emails is empty", %{base_params: params} do
      params = Map.put(params, :guest_emails, [])

      assert {:ok, meeting} = CreateAdHoc.execute(params)
      assert Guests.list_for_meeting(meeting.id) == []
    end

    test "creates zero guests when guest_emails key is absent", %{base_params: params} do
      assert {:ok, meeting} = CreateAdHoc.execute(params)
      assert Guests.list_for_meeting(meeting.id) == []
    end

    test "rolls the whole meeting back when a guest email is invalid", %{base_params: params} do
      params = Map.put(params, :guest_emails, ["not-a-valid-email"])

      assert {:error, _reason} = CreateAdHoc.execute(params)

      # No meeting persisted (transaction rolled back), so no guests either
      assert Repo.aggregate(MeetingSchema, :count) == 0
    end

    test "returns error when attendee_email is missing", %{base_params: params} do
      params = %{params | attendee_email: nil}
      assert {:error, _reason} = CreateAdHoc.execute(params)
    end

    test "returns error when attendee_name is missing", %{base_params: params} do
      params = %{params | attendee_name: nil}
      assert {:error, _reason} = CreateAdHoc.execute(params)
    end

    test "returns error when end_time is before start_time", %{base_params: params} do
      params = %{params | end_time: DateTime.add(params.start_time, -1, :hour)}
      assert {:error, _reason} = CreateAdHoc.execute(params)
    end

    test "returns error when title is blank", %{base_params: params} do
      params = %{params | title: ""}
      assert {:error, _reason} = CreateAdHoc.execute(params)
    end

    test "rejects the organiser booking themselves as the guest", %{
      base_params: params,
      user: user
    } do
      params = %{params | attendee_email: user.email}

      assert {:error, :attendee_is_organizer} =
               CreateAdHoc.execute(params)
    end

    test "rejects self-booking regardless of case or surrounding whitespace", %{
      base_params: params,
      user: user
    } do
      params = %{params | attendee_email: "  #{String.upcase(user.email)}  "}

      assert {:error, :attendee_is_organizer} =
               CreateAdHoc.execute(params)
    end

    test "a rejected self-booking creates no meeting and schedules no email", %{
      base_params: params,
      user: user
    } do
      before_count = Repo.aggregate(MeetingSchema, :count)

      assert {:error, _reason} = CreateAdHoc.execute(%{params | attendee_email: user.email})

      assert Repo.aggregate(MeetingSchema, :count) == before_count
      refute_enqueued(worker: Tymeslot.Workers.EmailWorker)
    end

    test "still allows a guest address that merely resembles the organiser's", %{
      base_params: params,
      user: user
    } do
      [local, domain] = String.split(user.email, "@", parts: 2)
      params = %{params | attendee_email: "#{local}+guest@#{domain}"}

      assert {:ok, meeting} = CreateAdHoc.execute(params)
      assert meeting.attendee_email == "#{local}+guest@#{domain}"
    end
  end
end
