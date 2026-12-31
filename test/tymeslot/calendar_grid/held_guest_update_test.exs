defmodule Tymeslot.CalendarGrid.HeldGuestUpdateTest do
  @moduledoc """
  "Tell guests" holds an update for a while before it goes out. A move to
  another calendar and a write to a whole series delete the cached rows it
  is written from, so each sends it first: the guests get one email about
  the change, on the entry they already hold.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :notifications
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers

  import Tymeslot.Test.AttendeeEmailDelivery,
    only: [calendar_attachment: 1, deliver_all: 1, enqueued_jobs: 1]

  alias Tymeslot.CalendarGrid
  alias Tymeslot.CalendarGrid.Changes
  alias Tymeslot.CalendarGrid.GuestUpdate
  alias Tymeslot.CalendarGrid.SeriesTransfer
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Integrations.Calendar.Google.CalendarAPI, as: GoogleAPI
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Meetings.AttendeeNotifications
  alias Tymeslot.Meetings.AttendeeNotifications.Dispatcher
  alias Tymeslot.Meetings.AttendeeNotifications.MembershipWorker
  alias Tymeslot.Meetings.AttendeeNotifications.Worker
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Workers.EmailWorker

  @update "send_event_update_notification"

  @caldav_series """
  BEGIN:VCALENDAR
  VERSION:2.0
  BEGIN:VEVENT
  UID:series
  DTSTAMP:20260901T090000Z
  DTSTART;TZID=Europe/Berlin:20261102T090000
  DTEND;TZID=Europe/Berlin:20261102T100000
  RRULE:FREQ=WEEKLY;COUNT=3
  SUMMARY:Design review
  END:VEVENT
  END:VCALENDAR
  """

  @caldav_occurrence %{
    provider: "caldav",
    uid: "series_20261102T080000",
    provider_event_id: "/cal/series.ics",
    recurrence_rule: "FREQ=WEEKLY;COUNT=3",
    provider_metadata: %{"uid" => "series"}
  }

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot, :email_service_module, Tymeslot.Emails.EmailService)
    user = insert(:user)
    %{user: user, calendar: google(user), other: google(user)}
  end

  defp google(user) do
    insert(:calendar_integration,
      user: user,
      provider: "google",
      is_active: true,
      access_token_encrypted: Encryption.encrypt("valid_token"),
      refresh_token_encrypted: Encryption.encrypt("refresh_token"),
      token_expires_at: DateTime.add(DateTime.utc_now(), 3600),
      oauth_scope: "https://www.googleapis.com/auth/calendar",
      calendar_list: [%{"id" => "work", "name" => "Work", "selected" => true}]
    )
  end

  defp caldav_pair(user) do
    insert_list(2, :calendar_integration,
      user: user,
      provider: "caldav",
      calendar_paths: ["work"]
    )
  end

  # The event as an edit of its place left it, its guests told of the change.
  defp told(user, calendar, attrs \\ %{}) do
    event =
      insert(
        :provider_calendar_event,
        Map.merge(
          %{
            calendar_integration: calendar,
            provider: "google",
            provider_calendar_id: "work",
            uid: "review@google.com",
            provider_event_id: "review",
            summary: "Design review",
            location: "Room 9",
            all_day: false,
            start_at: ~U[2026-11-02 08:00:00.000000Z],
            end_at: ~U[2026-11-02 09:00:00.000000Z],
            timezone: "Europe/Berlin",
            attendees: [%{"email" => "ada@example.com"}],
            sync_state: "synced"
          },
          attrs
        )
      )

    integrations = CalendarGrid.list_active_integrations(user.id)

    assert {:ok, :sent} =
             Changes.tell_guests(
               user.id,
               integrations,
               %{event | location: "Room 4"},
               event,
               :this_only
             )

    assert [%{state: "scheduled"}] = all_enqueued(worker: Worker)
    assert all_enqueued(worker: EmailWorker) == []
    event
  end

  defp told_occurrence(user, calendar, attrs \\ %{}) do
    told(
      user,
      calendar,
      Map.merge(
        %{
          uid: "review@google.com_20261102T080000Z",
          provider_event_id: "series1_20261102T080000Z",
          recurring_event_id: "series1"
        },
        attrs
      )
    )
  end

  defp gone?(event) do
    ProviderCalendarEventQueries.get_by_uid(event.calendar_integration_id, event.uid) ==
      {:error, :not_found}
  end

  # One email about the change, written after the event's row went, and
  # nothing left waiting that could write another.
  defp assert_told_once(event) do
    assert gone?(event)
    assert all_enqueued(worker: Worker) == []

    assert [email] = deliver_all(@update)
    assert email.to == [{"", "ada@example.com"}]
    assert email.html_body =~ "Room 9"
    email
  end

  defp stub_move do
    stub(Tymeslot.CalendarMock, :create_event, fn _payload, _context ->
      {:ok, CreatedEvent.provider_minted("moved")}
    end)

    stub(Tymeslot.CalendarMock, :delete_event, fn _uid, _context, _opts -> :ok end)
  end

  defp move(user, event, integration),
    do: Changes.move_event(user.id, event, %{integration: integration, calendar_id: "work"})

  describe "a move to another calendar" do
    test "sends the held update, on the entry the guests hold", context do
      %{user: user, calendar: calendar, other: other} = context
      stub_move()
      event = told(user, calendar)
      held_until = GuestUpdate.held_until(event)

      assert {:ok, %{uid: moved_uid}} = move(user, event, other)
      assert moved_uid != event.uid

      email = assert_told_once(event)
      assert calendar_attachment(email).data =~ "UID:review@google.com"

      # The panel still open on the hold hears that it has gone out.
      integrations = CalendarGrid.list_active_integrations(user.id)
      assert {:ok, :already_sent} = GuestUpdate.cancel(user.id, integrations, event, held_until)
    end

    test "tells nobody when no update is held", context do
      %{user: user, calendar: calendar, other: other} = context
      stub_move()
      event = told(user, calendar)
      integrations = CalendarGrid.list_active_integrations(user.id)

      assert {:ok, :cancelled} =
               GuestUpdate.cancel(user.id, integrations, event, GuestUpdate.held_until(event))

      assert {:ok, _moved} = move(user, event, other)
      assert gone?(event)
      assert all_enqueued(worker: EmailWorker) == []
    end

    test "still moves the event when the update cannot be queued", context do
      %{user: user, calendar: calendar, other: other} = context
      stub_move()
      event = told(user, calendar)
      JobRefusal.refuse_inserts(JobRefusal.worker(EmailWorker))

      LogCapture.with_capture([scope: :test], fn ->
        assert {:ok, moved} = move(user, event, other)
        refute Map.has_key?(moved, :source)
      end)

      assert LogCapture.await_log("Could not send a guest update held")
      assert gone?(event)
    end
  end

  # A change of who attends that was saved while the calendar could not be
  # reached, and has reached it since, waits for its job to look again.
  describe "a change of guests still held" do
    test "invites the guest it added when the event moves", context do
      %{user: user, calendar: calendar, other: other} = context
      stub_move()
      event = synced_event(calendar, ["ada@example.com", "ben@example.com"])
      hold_guests(user, event, event.uid, ["ada@example.com"])

      assert {:ok, _moved} = move(user, event, other)

      assert [email] = assert_told_as_it_went(event)
      assert email.to == [{"", "ben@example.com"}]
      assert calendar_attachment(email).data =~ "STATUS:CONFIRMED"
      assert calendar_attachment(email).data =~ "UID:review@google.com"
    end

    test "cancels for the guest it removed when the event moves", context do
      %{user: user, calendar: calendar, other: other} = context
      stub_move()
      event = synced_event(calendar, ["ada@example.com"])
      hold_guests(user, event, event.uid, ["ada@example.com", "ben@example.com"])

      assert {:ok, _moved} = move(user, event, other)

      assert [email] = assert_told_as_it_went(event)
      assert email.to == [{"", "ben@example.com"}]
      assert calendar_attachment(email).data =~ "STATUS:CANCELLED"
    end

    test "still moves the event when the invitation cannot be queued", context do
      %{user: user, calendar: calendar, other: other} = context
      stub_move()
      event = synced_event(calendar, ["ada@example.com"])
      hold_guests(user, event, event.uid, [])
      JobRefusal.refuse_inserts(JobRefusal.worker(EmailWorker))

      LogCapture.with_capture([scope: :test], fn ->
        assert {:ok, moved} = move(user, event, other)
        refute Map.has_key?(moved, :source)
      end)

      assert LogCapture.await_log("Could not send a guest update held")
      assert gone?(event)
    end

    # A series made while the calendar could not be reached: its guests are
    # held under the series' uid, and a sync has since cached its dates.
    test "invites the guests of a new series when it moves", context do
      %{user: user} = context

      [caldav, other] = caldav_pair(user)
      event = synced_event(caldav, ["ada@example.com"], @caldav_occurrence)

      hold_guests(user, event, "series", [])

      assert {:ok, _moved} = move_series(user, event, other)

      assert [email] = assert_told_as_it_went(event)
      assert email.to == [{"", "ada@example.com"}]
    end
  end

  defp synced_event(calendar, guests, attrs \\ %{}) do
    insert(
      :provider_calendar_event,
      Map.merge(
        %{
          calendar_integration: calendar,
          provider: "google",
          provider_calendar_id: "work",
          uid: "review@google.com",
          provider_event_id: "review",
          summary: "Design review",
          all_day: false,
          start_at: ~U[2026-11-02 08:00:00.000000Z],
          end_at: ~U[2026-11-02 09:00:00.000000Z],
          attendees: Enum.map(guests, &%{"email" => &1}),
          sync_state: "synced"
        },
        attrs
      )
    )
  end

  # Those charged for the change are the guests before and after it.
  defp hold_guests(user, event, uid, before) do
    now = Enum.map(event.attendees, & &1["email"])
    invited!(user, %{uid: uid}, Enum.uniq(before ++ now))
    attendees = Enum.map(before, &%{"email" => &1})

    {:ok, :scheduled} =
      Dispatcher.schedule_membership(event.calendar_integration_id, uid, attendees, user.id)
  end

  defp assert_told_as_it_went(event) do
    assert gone?(event)
    assert all_enqueued(worker: MembershipWorker) == []
    deliver_all("send_calendar_invitation")
  end

  defp invited, do: guests_sent("request")
  defp cancelled, do: guests_sent("cancel")

  defp guests_sent(method) do
    for job <- enqueued_jobs("send_calendar_invitation"), job.args["method"] == method do
      job.args["attendee_email"]
    end
    |> Enum.sort()
  end

  describe "a write to the whole series" do
    test "an edit of every occurrence sends the update held for one", context do
      %{user: user, calendar: calendar} = context
      stub_series()
      event = told_occurrence(user, calendar)

      assert {:ok, _updated} = rename_series(user, event)

      # The held update is about the change made before this edit.
      email = assert_told_once(event)
      refute email.html_body =~ "Renamed for all"
    end

    test "an edit of every occurrence invites the guests still held", context do
      %{user: user} = context
      [first, _second] = caldav_series(user, ["ada@example.com", "ben@example.com"])
      hold_guests(user, first, "series", ["ada@example.com"])

      assert {:ok, _updated} = rename_series(user, first)

      assert [email] = assert_told_as_it_went(first)
      assert email.to == [{"", "ben@example.com"}]
      assert calendar_attachment(email).data =~ "STATUS:CONFIRMED"
    end

    for {date, index} <- [first: 0, later: 1] do
      test "an edit made from its #{date} date invites them to the series as edited", context do
        %{user: user} = context
        series = caldav_series(user, ["ada@example.com", "ben@example.com"])
        hold_guests(user, hd(series), "series", ["ada@example.com"])
        event = Enum.at(series, unquote(index))

        changes = %{
          summary: "Moved for all",
          start_at: DateTime.add(event.start_at, 4, :hour),
          end_at: DateTime.add(event.end_at, 5, :hour)
        }

        assert {:ok, _updated} = edit_series(user, event, changes)

        assert [email] = assert_told_as_it_went(event)
        assert email.to == [{"", "ben@example.com"}]

        invitation = calendar_attachment(email).data
        assert invitation =~ ":Moved for all"
        assert invitation =~ "DTSTART:20261102T120000Z"
        assert invitation =~ "DTEND:20261102T140000Z"
      end

      # The caller tells whom the edit itself added or removed.
      test "an edit of the guests from its #{date} date invites only those held", context do
        %{user: user} = context
        series = caldav_series(user, ["ada@example.com", "ben@example.com", "cleo@example.com"])
        hold_guests(user, hd(series), "series", ["ada@example.com"])
        guests = Enum.map(~w(ada@example.com cleo@example.com dan@example.com), &%{"email" => &1})

        event = Enum.at(series, unquote(index))
        assert {:ok, updated} = edit_series(user, event, %{attendees: guests})

        assert [email] = assert_told_as_it_went(event)
        assert email.to == [{"", "cleo@example.com"}]

        # Ben's invitation never went out, so there is nothing to cancel.
        assert %{added: {:ok, :sent}, removed: {:ok, :noop}} =
                 AttendeeNotifications.membership_changed(event, updated, user.id)

        assert invited() == ["cleo@example.com", "dan@example.com"]
        assert cancelled() == []
      end

      test "an edit from its #{date} date cancels for a guest invited before those held",
           context do
        %{user: user} = context
        series = caldav_series(user, ["ada@example.com", "ben@example.com"])
        hold_guests(user, hd(series), "series", ["ada@example.com"])

        event = Enum.at(series, unquote(index))
        assert {:ok, updated} = edit_series(user, event, %{attendees: []})

        assert %{removed: {:ok, :sent}} =
                 AttendeeNotifications.membership_changed(event, updated, user.id)

        assert invited() == []
        assert cancelled() == ["ada@example.com"]
      end
    end

    # The panel goes on from the event the write to the series answered.
    test "a guest invited since is told of being removed by a later edit", context do
      %{user: user} = context
      [first, _second] = caldav_series(user, ["ada@example.com", "ben@example.com"])
      answered = %{first | never_invited: ["ben@example.com"]}

      assert {:ok, updated} =
               Changes.update_event(
                 user.id,
                 answered,
                 %{attendees: [%{"email" => "ada@example.com"}]},
                 recurrence_scope: :this_only
               )

      assert %{removed: {:ok, :sent}} =
               AttendeeNotifications.membership_changed(answered, updated, user.id)

      assert cancelled() == ["ben@example.com"]
    end

    # The dates before the split keep the guest, who is invited to them.
    test "a guest removed from a later date on is invited, and told that those are off",
         context do
      %{user: user} = context
      [first, second] = caldav_series(user, ["ada@example.com", "ben@example.com"])
      hold_guests(user, first, "series", ["ada@example.com"])

      stub(Tymeslot.HTTPClientMock, :put, fn _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 201, body: "", headers: %{}}}
      end)

      assert {:ok, updated} =
               Changes.update_event(
                 user.id,
                 second,
                 %{attendees: [%{"email" => "ada@example.com"}]},
                 recurrence_scope: :following
               )

      assert invited() == ["ben@example.com"]

      assert %{removed: {:ok, :sent}} =
               AttendeeNotifications.membership_changed(second, updated, user.id)

      assert cancelled() == ["ben@example.com"]
    end

    test "a move of the series sends the update held for one", context do
      %{user: user, calendar: calendar, other: other} = context
      event = told_occurrence(user, calendar)

      assert {:ok, _moved} = move_series(user, event, other)
      assert_told_once(event)
    end

    # The copy was made from the series as the calendar holds it. A change of
    # one date waits in the offline queue only where it was queued before the
    # grid refused to queue those.
    test "says nothing of a change that never reached the calendar", %{user: user} do
      [caldav, other] = caldav_pair(user)
      event = told(user, caldav, Map.put(@caldav_occurrence, :sync_state, "locally_modified"))

      assert {:ok, _moved} = move_series(user, event, other)
      assert gone?(event)
      assert all_enqueued(worker: EmailWorker) == []
    end
  end

  # The first two dates of `@caldav_series`, on a server that takes one write.
  defp caldav_series(user, guests) do
    with_scoped_config(:tymeslot, :calendar_module, Operations)

    caldav =
      insert(:calendar_integration,
        user: user,
        provider: "caldav",
        base_url: "https://caldav.example.com",
        calendar_paths: ["/cal/"]
      )

    expect(Tymeslot.HTTPClientMock, :put, fn _url, _body, _headers, _opts ->
      {:ok, %Req.Response{status: 201, body: "", headers: %{}}}
    end)

    for {stamp, start_at} <- [
          {"20261102T090000", ~U[2026-11-02 08:00:00.000000Z]},
          {"20261109T090000", ~U[2026-11-09 08:00:00.000000Z]}
        ] do
      synced_event(caldav, guests, %{
        provider: "caldav",
        provider_calendar_id: "/cal/",
        uid: "series_#{stamp}",
        provider_event_id: "/cal/series.ics",
        start_at: start_at,
        end_at: DateTime.add(start_at, 1, :hour),
        timezone: "Europe/Berlin",
        recurrence_rule: "FREQ=WEEKLY;COUNT=3",
        provider_metadata: %{"uid" => "series"},
        etag: "\"etag-1\"",
        raw_ical: @caldav_series
      })
    end
  end

  defp stub_series do
    with_scoped_config(:tymeslot, :calendar_module, Operations)
    with_scoped_config(:tymeslot, :google_calendar_api_module, GoogleAPI)

    master = %{
      "id" => "series1",
      "summary" => "Design review",
      "start" => %{"dateTime" => "2026-06-01T09:00:00+02:00", "timeZone" => "Europe/Berlin"},
      "end" => %{"dateTime" => "2026-06-01T10:00:00+02:00", "timeZone" => "Europe/Berlin"},
      "recurrence" => ["RRULE:FREQ=WEEKLY;BYDAY=MO"]
    }

    stub(Tymeslot.HTTPClientMock, :request, fn _method, _url, _body, _headers, _opts ->
      {:ok, %Req.Response{status: 200, body: Jason.encode!(master)}}
    end)
  end

  defp rename_series(user, event), do: edit_series(user, event, %{summary: "Renamed for all"})

  defp edit_series(user, event, changes),
    do: Changes.update_event(user.id, event, changes, recurrence_scope: :all)

  defp move_series(user, event, integration) do
    written = %{uid: "moved@google.com", id: "series2", calendar_id: "work", source: :removed}

    SeriesTransfer.move(user.id, event, %{integration: integration, calendar_id: "work"},
      writer: fn _family, _transfer -> {:ok, written} end
    )
  end
end
