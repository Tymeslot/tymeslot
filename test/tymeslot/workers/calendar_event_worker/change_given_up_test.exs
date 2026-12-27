defmodule Tymeslot.Workers.CalendarEventWorker.ChangeGivenUpTest do
  @moduledoc """
  A booking that moved or was cancelled, and whose calendar event could not
  follow: its host is told once, with what to do by hand.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :calendar
  @moduletag :emails
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers

  import Tymeslot.WorkerTestHelpers,
    only: [booked_event: 1, setup_calendar_scenario_with_paths: 0]

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.WriteRefusal
  alias Tymeslot.Meetings.VideoRoomAttachment
  alias Tymeslot.Test.CalDAVAccountStub
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!

  for {action, status} <- [{"update", :confirmed}, {"delete", :cancelled}] do
    describe "the host of a booking whose #{action} was given up on" do
      setup do
        %{meeting: booked(status: unquote(status)), action: unquote(action)}
      end

      test "is told at once when the calendar refuses it", ctx do
        fail_writes(:refused)

        assert {:discard, _reason} = run(ctx.action, ctx.meeting)

        assert [%{"change" => unquote(action), "error_reason" => "refused"}] =
                 notices(ctx.meeting)
      end

      test "is told so whatever the calendar's own reason", ctx do
        fail_writes({:refused, {:response_code, "ErrorAccessDenied"}})

        assert {:discard, _reason} = run(ctx.action, ctx.meeting)
        assert [%{"error_reason" => "refused"}] = notices(ctx.meeting)
      end

      test "is told once the waits and the attempts for an outage are spent", ctx do
        fail_writes(:server_error)

        assert {:snooze, _seconds} = run(ctx.action, ctx.meeting, attempt: 5)
        assert {:error, _reason} = run(ctx.action, ctx.meeting, attempt: 4, waited: 12)
        assert notices(ctx.meeting) == []

        assert {:error, _reason} = run(ctx.action, ctx.meeting, attempt: 5, waited: 12)
        assert [%{"error_reason" => "server_error"}] = notices(ctx.meeting)
      end

      test "is told when the calendar still refuses the login on the last attempt" do
        meeting = booked(status: unquote(status), provider: "exchange")
        fail_writes(:unauthorized)

        assert {:error, :login_refused} = run(unquote(action), meeting, attempt: 4)
        assert notices(meeting) == []

        assert {:error, :login_refused} = run(unquote(action), meeting, attempt: 5)
        assert [%{"error_reason" => "login_refused"}] = notices(meeting)
      end

      test "is told once the wait for the operator and the attempts are spent", ctx do
        fail_writes(:oauth_client_rejected)
        waited = [waited: 11, operator_waits: 11]

        assert {:error, _reason} = run(ctx.action, ctx.meeting, [attempt: 4] ++ waited)
        assert notices(ctx.meeting) == []

        assert {:error, _reason} = run(ctx.action, ctx.meeting, [attempt: 5] ++ waited)
        assert [%{"change" => unquote(action)}] = notices(ctx.meeting)
      end

      test "is told when the calendar it is in left the list", ctx do
        fail_writes(:booking_calendar_unavailable)

        assert {:discard, _reason} = run(ctx.action, ctx.meeting)

        assert [%{"change" => unquote(action), "error_reason" => "booking_calendar_unavailable"}] =
                 notices(ctx.meeting)
      end

      # That one asks them to reconnect, which is all they can do.
      test "gets the reconnection email alone when the connection lost its access", ctx do
        fail_writes(:unauthorized)

        assert {:discard, "Authentication failed"} = run(ctx.action, ctx.meeting)
        assert notices(ctx.meeting) == []
        assert [_reconnect] = all_enqueued(worker: EmailWorker)
      end

      # No second reconnection email goes out, and the first one was about an
      # earlier booking.
      test "is told when the connection was waiting to be reconnected already", ctx do
        integration = Repo.get!(CalendarIntegrationSchema, ctx.meeting.calendar_integration_id)
        {:ok, _flagged, :new_flag} = WriteRefusal.flag(integration)
        assert [_reconnect] = all_enqueued(worker: EmailWorker)

        fail_writes(:unauthorized)

        assert {:discard, "Authentication failed"} = run(ctx.action, ctx.meeting)

        assert [%{"change" => unquote(action), "error_reason" => "access_refused"}] =
                 notices(ctx.meeting)
      end

      test "hears nothing about a meeting that is over" do
        meeting = booked(status: unquote(status), minutes: -120)
        fail_writes(:refused)

        assert {:discard, _reason} = run(unquote(action), meeting)
        assert notices(meeting) == []
      end

      test "hears nothing without a calendar", ctx do
        fail_writes(:no_calendar_integration)

        assert {:discard, _reason} = run(ctx.action, ctx.meeting)
        assert notices(ctx.meeting) == []
      end

      test "hears nothing of a CalDAV write the next sync makes" do
        %{meeting: meeting} = setup_calendar_scenario_with_paths()
        meeting = move(meeting, 60 * 24, status: unquote(status))
        fail_writes({:refused, :forbidden})

        assert {:discard, _reason} = run(unquote(action), meeting)
        assert notices(meeting) == []
      end
    end
  end

  test "a create that found the event there is reported as the change it became" do
    meeting = booked([])
    fail_writes(:refused)

    assert {:discard, _reason} = run("create", meeting)
    assert [%{"change" => "update"}] = notices(meeting)
  end

  test "an event the calendar has but cannot update is reported" do
    meeting = booked([])
    stub(GoogleCalendarAPIMock, :list_calendars, fn _integration -> {:ok, []} end)

    stub(Tymeslot.CalendarMock, :fetch_event, fn _ref, _meeting -> {:error, :not_found} end)
    stub(Tymeslot.CalendarMock, :update_event, fn _id, _data, _ctx -> {:error, :not_found} end)

    stub(Tymeslot.CalendarMock, :create_event, fn _data, _ctx ->
      {:error, :precondition_failed}
    end)

    assert {:error, :calendar_event_not_updatable} = run("update", meeting, attempt: 5)
    assert [%{"error_reason" => "calendar_event_not_updatable"}] = notices(meeting)
  end

  # The create finds the event there, so it is as much a change as the update.
  test "so is one a create finds without knowing its id" do
    meeting = booked(provider: "caldav", provider_event_id: nil)
    CalDAVAccountStub.stub_without_events()

    stub(Tymeslot.CalendarMock, :fetch_event, fn _ref, _meeting -> {:error, :not_found} end)
    stub(Tymeslot.CalendarMock, :update_event, fn _id, _data, _ctx -> {:error, :not_found} end)

    stub(Tymeslot.CalendarMock, :create_event, fn _data, _ctx ->
      {:error, :precondition_failed}
    end)

    assert {:error, :calendar_event_not_updatable} = run("create", meeting, attempt: 5)
    assert [%{"change" => "update"}] = notices(meeting)
  end

  # Its booking is on "event-1".
  for {event_id, status, change, left_to_do} <- [
        {"event-1", :confirmed, "update", "the event not replaced is to be put right"},
        {"old-event", :confirmed, "replaced", "only the old event is to be removed"},
        {"old-event", :cancelled, "delete", "a cancelled booking's old event is to be removed"}
      ] do
    test "a replacement given up on is reported: #{left_to_do}" do
      meeting = booked(provider: "outlook", status: unquote(status))
      fail_writes(:refused)

      assert {:discard, _reason} = replace(meeting, unquote(event_id))
      assert [%{"change" => unquote(change)}] = notices(meeting)
    end
  end

  test "one change is told once, the next one again" do
    meeting = booked([])
    fail_writes(:refused)

    for _write <- 1..2, do: run("update", meeting)
    assert [_moved] = notices(meeting)

    meeting = move(meeting, 60 * 24 * 5)
    run("update", meeting)
    assert [_moved, _moved_again] = notices(meeting)

    meeting = meeting |> Changeset.change(status: :cancelled) |> Repo.update!()
    run("delete", meeting)

    assert ["delete", "update", "update"] =
             meeting |> notices() |> Enum.map(& &1["change"]) |> Enum.sort()
  end

  # The host may have entered the time in between by hand.
  test "a booking moved away and back is told of each time" do
    meeting = booked([])
    first_time = meeting.start_time
    fail_writes(:refused)

    for hours <- [1, 0, 1], reduce: meeting do
      meeting ->
        meeting = move_to(meeting, DateTime.add(first_time, hours, :hour))
        run("update", meeting)
        meeting
    end

    assert [_moved, _moved_again, _moved_back] = notices(meeting)
  end

  # The video room is written by an update of its own, which meets the same
  # calendar.
  test "a new booking refused twice is told once" do
    meeting = booked(provider_event_id: nil)
    fail_writes(:refused)

    assert {:discard, _reason} = run("create", meeting)
    assert {:discard, _reason} = run("update", meeting)

    assert [%{"change" => "create"}] = notices(meeting)
  end

  # Its people were told of the booking without the link, so the link is a new
  # revision of the calendar entry, though the booking has not moved.
  test "a new booking refused again for its late video link is told once" do
    meeting = booked(provider_event_id: nil, announced_without_link_at: DateTime.utc_now(:second))
    fail_writes(:refused)

    assert {:discard, _reason} = run("create", meeting)
    linked = add_video_link(meeting)
    assert linked.ical_sequence == meeting.ical_sequence + 1
    assert {:discard, _reason} = run("update", linked)

    assert [%{"change" => "create"}] = notices(meeting)
  end

  test "a booking moved away and back is told of its first time again, with its late link too" do
    meeting =
      booked(provider_event_id: nil, announced_without_link_at: DateTime.utc_now(:second))

    fail_writes(:refused)
    assert {:discard, _reason} = run("create", meeting)

    away = move_to(meeting, DateTime.add(meeting.start_time, 1, :hour))
    assert {:discard, _reason} = run("update", away)

    back = away |> move_to(meeting.start_time) |> add_video_link()
    assert {:discard, _reason} = run("update", back)

    assert [_booked, _moved, _moved_back] = notices(meeting)
  end

  # Where it takes place is part of what the host enters.
  test "a booking put on another room at the same time is told again" do
    meeting = booked([])
    fail_writes(:refused)
    assert {:discard, _reason} = run("update", meeting)

    elsewhere = move_to(meeting, meeting.start_time, location: "Room 2")
    assert {:discard, _reason} = run("update", elsewhere)

    assert [_booked, _elsewhere] = notices(meeting)
  end

  describe "the email" do
    setup do
      with_scoped_config(:tymeslot, :email_service_module, Tymeslot.Emails.EmailService)
    end

    test "for a moved booking gives the details to enter" do
      email = "update" |> given_up(booked(title: "Intro with Ada")) |> delivered()

      assert email.subject =~ ~s(update "Intro with Ada" in your calendar)

      for body <- [email.html_body, email.text_body] do
        assert body =~ "Intro with Ada"
        assert body =~ "may still show the earlier time"
        assert body =~ "set the event to the details above"
        assert body =~ "Your calendar declined the change."
        refute body =~ "add this meeting to your calendar"
      end
    end

    test "says to reconnect a calendar that lost its access" do
      meeting = booked([])
      integration = Repo.get!(CalendarIntegrationSchema, meeting.calendar_integration_id)
      {:ok, _flagged, :new_flag} = WriteRefusal.flag(integration)
      fail_writes(:unauthorized)

      assert {:discard, _reason} = run("update", meeting)
      assert [args] = notices(meeting)
      email = delivered(args)

      for body <- [email.html_body, email.text_body],
          do: assert(body =~ "Reconnect the calendar in Tymeslot")
    end

    test "for a cancelled booking asks to remove the event" do
      email =
        "delete"
        |> given_up(booked(title: "Intro with Ada", status: :cancelled))
        |> delivered()

      assert email.subject =~ ~s(remove "Intro with Ada" from your calendar)

      for body <- [email.html_body, email.text_body] do
        assert body =~ "no longer takes place"
        assert body =~ "delete the event if it is still there"
        assert body =~ "may still be at its previous time"
        refute body =~ "set the event to the details"
      end
    end

    test "for a replaced booking asks to remove the old event only" do
      meeting = booked(provider: "outlook", title: "Intro with Ada")
      fail_writes(:refused)

      assert {:discard, _reason} = replace(meeting, "old-event")
      assert [args] = notices(meeting)
      email = delivered(args)

      assert email.subject =~ ~s(remove the old event of "Intro with Ada")

      for body <- [email.html_body, email.text_body] do
        assert body =~ "may appear twice"
        assert body =~ "keep the other"
        refute body =~ "set the event to the details"
        refute body =~ "add one"
      end
    end

    test "is not sent once the booking has been cancelled since" do
      meeting = booked([])
      job = given_up("update", meeting)
      meeting |> Changeset.change(status: :cancelled) |> Repo.update!()

      assert {:discard, reason} = perform_job(EmailWorker, job)
      assert EmailWorker.expected_outcome?(reason)
      refute_received {:email, _email}
    end
  end

  test "nothing is said of a change that lands after an outage" do
    meeting = booked([])
    fail_writes(:server_error)
    assert {:snooze, _seconds} = run("update", meeting)

    stub(Tymeslot.CalendarMock, :fetch_event, fn _ref, read -> {:ok, [booked_event(read)]} end)
    stub(Tymeslot.CalendarMock, :update_event, fn _id, _data, _ctx -> :ok end)
    assert :ok = run("update", meeting, waited: 1)
    assert notices(meeting) == []
  end

  defp given_up(action, meeting) do
    fail_writes(:refused)
    assert {:discard, _reason} = run(action, meeting)
    assert [args] = notices(meeting)
    args
  end

  defp delivered(args) do
    assert :ok = perform_job(EmailWorker, args)
    assert_received {:email, email}
    email
  end

  defp booked(attrs) do
    {provider, attrs} = Keyword.pop(attrs, :provider, "google")
    {minutes, attrs} = Keyword.pop(attrs, :minutes, 60 * 24 * 3)
    start_time = DateTime.add(DateTime.utc_now(:second), minutes, :minute)
    integration = insert(:calendar_integration, provider: provider)

    insert(
      :meeting,
      Keyword.merge(
        [
          organizer_user_id: integration.user_id,
          calendar_integration_id: integration.id,
          provider_event_id: "event-1",
          start_time: start_time,
          end_time: DateTime.add(start_time, 30, :minute)
        ],
        attrs
      )
    )
  end

  defp move(meeting, minutes, attrs \\ []),
    do: move_to(meeting, DateTime.add(DateTime.utc_now(:second), minutes, :minute), attrs)

  # As a reschedule does, which makes it a new revision of the calendar entry.
  defp move_to(meeting, start_time, attrs \\ []) do
    changes = [
      start_time: start_time,
      end_time: DateTime.add(start_time, 30, :minute),
      ical_sequence: meeting.ical_sequence + 1
    ]

    meeting |> Changeset.change(changes ++ attrs) |> Repo.update!()
  end

  defp add_video_link(meeting) do
    {:ok, linked} =
      VideoRoomAttachment.persist(meeting, %{
        meeting_url: "https://meet.example.com/room",
        video_room_id: "room-1",
        video_provider: "custom",
        video_room_enabled: true,
        video_room_created_at: DateTime.utc_now()
      })

    linked
  end

  defp fail_writes(reason) do
    stub(Tymeslot.CalendarMock, :create_event, fn _data, _ctx -> {:error, reason} end)
    stub(Tymeslot.CalendarMock, :update_event, fn _id, _data, _ctx -> {:error, reason} end)
    stub(Tymeslot.CalendarMock, :delete_event, fn _id, _ctx, _opts -> {:error, reason} end)
    # A write that has waited reads the event first.
    stub(Tymeslot.CalendarMock, :fetch_event, fn _ref, _meeting -> {:error, reason} end)
  end

  defp run(action, meeting, opts \\ []) do
    perform_job(CalendarEventWorker, %{"action" => action, "meeting_id" => meeting.id},
      attempt: Keyword.get(opts, :attempt, 1),
      meta: %{
        "snoozed" => Keyword.get(opts, :waited, 0),
        "operator_waits" => Keyword.get(opts, :operator_waits, 0)
      }
    )
  end

  defp replace(meeting, event_id) do
    perform_job(CalendarEventWorker, %{
      "action" => "replace",
      "meeting_id" => meeting.id,
      "event_id" => event_id
    })
  end

  defp notices(meeting) do
    [
      worker: EmailWorker,
      args: %{"action" => "send_calendar_sync_error", "meeting_id" => meeting.id}
    ]
    |> all_enqueued()
    |> Enum.map(& &1.args)
  end
end
