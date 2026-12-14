defmodule Tymeslot.CalendarGrid.EventDeletionMovedTest do
  @moduledoc """
  Deleting an Outlook, CalDAV or Exchange event that was moved to another
  calendar since the last sync. The move gives it a new id or href, so the
  delete gets a 404 (Exchange: `ErrorItemNotFound`) for an event that still
  exists: the delete fails, and the booking and the cached rows stay. The
  delete runs down to HTTP, where that answer is given.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Test.CalendarGridHelpers

  alias Tymeslot.CalendarGrid.Changes
  alias Tymeslot.ExchangeCase
  alias Tymeslot.ExchangeMailbox
  alias Tymeslot.ExchangeSyncStubs
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPI, as: OutlookCalendarAPI
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Integrations.Calendar.SeriesRuleQueries
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.CalDAVAccountStub
  alias Tymeslot.Workers.EmailWorker

  @standup %{
    summary: "Standup",
    start_at: ~U[2026-06-02 09:00:00.000000Z],
    end_at: ~U[2026-06-02 09:30:00.000000Z]
  }

  setup :verify_on_exit!

  setup do
    stub_with(Tymeslot.CalendarMock, Operations)
    stub_with(OutlookCalendarAPIMock, OutlookCalendarAPI)
    %{user: insert(:user)}
  end

  describe "a single event" do
    test "moved in Outlook keeps its booking", %{user: user} do
      event = insert_event(outlook(user), @standup, outlook_row("old-id", uid: "ical-1"))
      meeting = booking(user, event)
      mailbox(%{"new-id" => "ical-1"})

      assert Changes.delete_event(user.id, event) == refused(:not_found)
      assert_kept(event, meeting)
    end

    test "moved on a CalDAV server keeps its booking", %{user: user} do
      event = insert_event(caldav(user), @standup, caldav_row(uid: "standup"))
      meeting = booking(user, event)
      account(%{resources: %{"/team/" => [{"/team/moved.ics", ical("standup")}]}})

      assert Changes.delete_event(user.id, event) == refused(:not_found)
      assert_kept(event, meeting)
    end

    # The offline queue replays the delete alone, whose 404 it takes for done.
    test "is not queued when the CalDAV account cannot be searched", %{user: user} do
      event = insert_event(caldav(user), @standup, caldav_row(uid: "standup"))
      meeting = booking(user, event)
      account(%{failing: %{"/team/" => 503}})

      assert {:error, %{retry: :not_queued}} = Changes.delete_event(user.id, event)
      assert_kept(event, meeting)
    end
  end

  describe "an Outlook series" do
    setup %{user: user} do
      outlook = outlook(user)

      {:ok, _rule} =
        SeriesRuleQueries.put(outlook.id, "master", %{
          rule: "FREQ=WEEKLY",
          master_start: nil,
          ical_uid: "series-ical",
          fetched_at: DateTime.utc_now(:second)
        })

      [clicked, other] =
        for n <- 1..2 do
          attrs = outlook_row("occurrence-#{n}", uid: "ical-#{n}", recurring_event_id: "master")
          insert_event(outlook, @standup, attrs)
        end

      %{clicked: clicked, other: other}
    end

    for scope <- [:occurrence, :series] do
      test "moved to another calendar is not deleted (#{scope})", ctx do
        mailbox(%{"new-master" => "series-ical"})

        assert Changes.delete_event(ctx.user.id, ctx.clicked, unquote(scope)) ==
                 refused(:not_found)

        assert cached?(ctx.clicked) and cached?(ctx.other)
      end
    end

    test "still in place has lost the occurrence that answers 404", ctx do
      mailbox(%{"master" => "series-ical"})

      assert {:ok, _deleted} = Changes.delete_event(ctx.user.id, ctx.clicked, :occurrence)
      refute cached?(ctx.clicked)
      assert cached?(ctx.other)
    end

    test "that is gone counts as deleted", ctx do
      mailbox(%{})

      assert {:ok, _deleted} = Changes.delete_event(ctx.user.id, ctx.clicked, :series)
      refute cached?(ctx.clicked) or cached?(ctx.other)
    end
  end

  # The occurrence's own iCalendar UID names only that occurrence, so a
  # search by it would find nothing and pass a moved series off as gone.
  describe "an Outlook series whose iCalendar UID is not cached" do
    setup %{user: user} do
      outlook = outlook(user)

      {:ok, _rule} =
        SeriesRuleQueries.put(outlook.id, "master", %{
          rule: "FREQ=WEEKLY",
          master_start: nil,
          ical_uid: nil,
          fetched_at: DateTime.utc_now(:second)
        })

      [clicked, other] =
        for n <- 1..2 do
          attrs = outlook_row("occurrence-#{n}", uid: "ical-#{n}", recurring_event_id: "master")
          insert_event(outlook, @standup, attrs)
        end

      %{clicked: clicked, other: other}
    end

    for scope <- [:occurrence, :series] do
      test "is not deleted when neither it nor its master is where it was (#{scope})", ctx do
        mailbox(%{})

        assert {:error, %{reason: :unconfirmed, retry: :not_queued}} =
                 Changes.delete_event(ctx.user.id, ctx.clicked, unquote(scope))

        assert cached?(ctx.clicked) and cached?(ctx.other)
      end
    end
  end

  describe "a CalDAV series" do
    setup %{user: user} do
      caldav = caldav(user)

      [clicked, other] =
        for key <- ["20260602T090000", "20260609T090000"] do
          attrs = [
            uid: "standup_#{key}",
            recurrence_rule: "FREQ=WEEKLY",
            provider_metadata: %{"uid" => "standup"}
          ]

          insert_event(caldav, @standup, caldav_row(attrs))
        end

      %{clicked: clicked, other: other}
    end

    for scope <- [:occurrence, :series] do
      test "moved to another calendar is not deleted (#{scope})", ctx do
        account(%{resources: %{"/team/" => [{"/team/moved.ics", ical("standup")}]}})

        assert Changes.delete_event(ctx.user.id, ctx.clicked, unquote(scope)) ==
                 refused(:not_found)

        assert cached?(ctx.clicked) and cached?(ctx.other)
      end

      test "that is gone counts as deleted, with all its dates (#{scope})", ctx do
        account(%{})

        assert {:ok, _deleted} = Changes.delete_event(ctx.user.id, ctx.clicked, unquote(scope))
        refute cached?(ctx.clicked) or cached?(ctx.other)
      end
    end
  end

  # Against a stateful mailbox (`Tymeslot.ExchangeMailbox`), whose delete of
  # an item id it no longer holds answers `ErrorItemNotFound`.
  describe "an Exchange event" do
    setup %{user: user} do
      with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
      ExchangeCase.reset_breaker()

      mailbox = ExchangeMailbox.start()
      exchange = ExchangeMailbox.integration(user)
      day = Date.add(Date.utc_today(), 10)

      id =
        ExchangeMailbox.put(mailbox, %{
          "Subject" => "Standup",
          "Start" => "#{day}T09:00:00Z",
          "End" => "#{day}T09:30:00Z"
        })

      :ok = ExchangeSyncStubs.run(exchange)
      [event] = ExchangeSyncStubs.grid_rows(exchange)

      %{mailbox: mailbox, id: id, event: event, meeting: booking(user, event)}
    end

    test "moved in Outlook keeps its booking", ctx do
      moved = ExchangeMailbox.move(ctx.mailbox, ctx.id, "second-folder")

      assert Changes.delete_event(ctx.user.id, ctx.event) == refused(:not_found)
      assert_kept(ctx.event, ctx.meeting)
      assert Map.has_key?(ExchangeMailbox.items(ctx.mailbox), moved)
    end

    test "moved to a calendar the integration does not read keeps its booking", ctx do
      ExchangeMailbox.add_folder(ctx.mailbox, "archive-folder")
      ExchangeMailbox.move(ctx.mailbox, ctx.id, "archive-folder")

      assert Changes.delete_event(ctx.user.id, ctx.event) == refused(:not_found)
      assert_kept(ctx.event, ctx.meeting)
    end

    # The server cuts a `FindItem` view at its `FindCountLimit`, earliest
    # first, so a read of the whole sync window would stop short of the event.
    test "moved to a calendar too busy to read in full keeps its booking", ctx do
      moved = ExchangeMailbox.move(ctx.mailbox, ctx.id, "second-folder")
      ExchangeMailbox.limit_find(ctx.mailbox, 3)
      ExchangeMailbox.crowd(ctx.mailbox, "second-folder", ctx.event.start_at, 4)

      assert Changes.delete_event(ctx.user.id, ctx.event) == refused(:not_found)
      assert_kept(ctx.event, ctx.meeting)
      assert Map.has_key?(ExchangeMailbox.items(ctx.mailbox), moved)
    end

    test "moved and rescheduled before a sync keeps its booking", ctx do
      moved = ExchangeMailbox.move(ctx.mailbox, ctx.id, "second-folder")
      start = DateTime.add(ctx.event.start_at, 10, :day)

      ExchangeMailbox.change(ctx.mailbox, moved, %{
        "Start" => DateTime.to_iso8601(start),
        "End" => start |> DateTime.add(30, :minute) |> DateTime.to_iso8601()
      })

      assert Changes.delete_event(ctx.user.id, ctx.event) == refused(:not_found)
      assert_kept(ctx.event, ctx.meeting)
    end

    test "deleted in Outlook counts as deleted", ctx do
      ExchangeMailbox.remove(ctx.mailbox, ctx.id)

      assert {:ok, _deleted} = Changes.delete_event(ctx.user.id, ctx.event)
      refute cached?(ctx.event)
    end

    # Gone from around its own time, the event is looked for over the whole
    # sync window, which the server cuts short.
    test "deleted beside a calendar too busy to read in full is reported unconfirmed", ctx do
      ExchangeMailbox.remove(ctx.mailbox, ctx.id)
      ExchangeMailbox.limit_find(ctx.mailbox, 3)
      ExchangeMailbox.crowd(ctx.mailbox, "second-folder", ctx.event.start_at, 4)

      assert {:error, %{reason: :unconfirmed, retry: :not_queued, cause: :truncated}} =
               Changes.delete_event(ctx.user.id, ctx.event)

      assert_kept(ctx.event, ctx.meeting)
    end

    # A sync during the undo window drops the row of the moved event, so the
    # job looks it up from what it stored, its start included.
    test "moved to a calendar too busy to read in full while its delete waited keeps its booking",
         ctx do
      Phoenix.PubSub.subscribe(Tymeslot.PubSub, "calendar_events:#{ctx.user.id}")
      {:ok, token} = Changes.schedule_delete(ctx.user.id, ctx.event, :occurrence, delay: 0)

      {:ok, _row} =
        ProviderCalendarEventQueries.delete_by_uid(
          ctx.event.calendar_integration_id,
          ctx.event.uid
        )

      moved = ExchangeMailbox.move(ctx.mailbox, ctx.id, "second-folder")
      ExchangeMailbox.limit_find(ctx.mailbox, 3)
      ExchangeMailbox.crowd(ctx.mailbox, "second-folder", ctx.event.start_at, 4)
      Oban.drain_queue(queue: :calendar_events, with_scheduled: true)

      assert_receive {:calendar_delete_result, _user_id, ^token, {:failed, :not_found}}
      assert Map.has_key?(ExchangeMailbox.items(ctx.mailbox), moved)
      {:ok, kept} = MeetingQueries.get_meeting(ctx.meeting.id)
      assert kept.status == ctx.meeting.status
    end
  end

  defp refused(reason), do: {:error, %{reason: reason, retry: :not_queued}}

  defp assert_kept(event, meeting) do
    {:ok, kept} = MeetingQueries.get_meeting(meeting.id)
    assert {kept.status, kept.calendar_sync_status} == {meeting.status, nil}
    refute_enqueued(worker: EmailWorker)

    assert {:ok, %{sync_state: "synced"}} =
             ProviderCalendarEventQueries.get_by_uid(event.calendar_integration_id, event.uid)
  end

  defp cached?(event),
    do:
      match?(
        {:ok, _row},
        ProviderCalendarEventQueries.get_by_uid(event.calendar_integration_id, event.uid)
      )

  defp booking(user, event),
    do:
      insert(:meeting,
        organizer_user_id: user.id,
        calendar_integration_id: event.calendar_integration_id,
        provider_event_id: event.provider_event_id
      )

  defp outlook(user),
    do:
      insert(:calendar_integration,
        user: user,
        provider: "outlook",
        oauth_scope: "Calendars.ReadWrite",
        access_token_encrypted: Encryption.encrypt("valid_token"),
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600)
      )

  defp outlook_row(id, attrs),
    do: [provider_event_id: id, provider_calendar_id: "AAMkCal"] ++ attrs

  # A mailbox holding `events`, Graph ids to iCalendar UIDs: every delete of
  # an id it does not hold answers 404.
  defp mailbox(events) do
    expect(Tymeslot.HTTPClientMock, :request, fn :delete, _url, _body, _headers, _opts ->
      {:ok, %Req.Response{status: 404, body: ~s({"error":{"message":"Not Found"}})}}
    end)

    stub(OutlookCalendarAPIMock, :get_event, fn _integration, id ->
      if uid = events[id],
        do: {:ok, graph_event(id, uid)},
        else: {:error, :not_found, "Not Found"}
    end)

    stub(OutlookCalendarAPIMock, :find_events_by_ical_uid, fn _integration, ical_uid ->
      {:ok, for({id, ^ical_uid} <- events, do: %{"id" => id, "iCalUId" => ical_uid})}
    end)
  end

  defp graph_event(id, uid),
    do: %{
      "id" => id,
      "iCalUId" => uid,
      "subject" => "Standup",
      "start" => %{"dateTime" => "2026-06-02T09:00:00", "timeZone" => "UTC"},
      "end" => %{"dateTime" => "2026-06-02T09:30:00", "timeZone" => "UTC"}
    }

  defp caldav(user),
    do: insert(:calendar_integration, user: user, provider: "caldav", calendar_paths: ["/cal/"])

  defp caldav_row(attrs),
    do: [provider_event_id: "/cal/standup.ics", provider_calendar_id: "/cal/"] ++ attrs

  # An account whose old href answers 404; `extra` says where else to look
  # (see `CalDAVAccountStub`).
  defp account(extra) do
    account = Map.merge(%{calendars: ["/cal/", "/team/"]}, extra)
    missing = {:ok, %Req.Response{status: 404, body: ""}}

    stub(Tymeslot.HTTPClientMock, :delete, fn _url, _headers, _opts -> missing end)
    stub(Tymeslot.HTTPClientMock, :get, fn _url, _headers, _opts -> missing end)

    stub(Tymeslot.HTTPClientMock, :request, fn method, url, body, _headers, _opts ->
      CalDAVAccountStub.answer(account, method, url, body)
    end)
  end

  defp ical(uid),
    do: """
    BEGIN:VCALENDAR
    VERSION:2.0
    BEGIN:VEVENT
    UID:#{uid}
    DTSTAMP:20260101T090000Z
    DTSTART:20260602T090000Z
    DTEND:20260602T093000Z
    SUMMARY:Standup
    END:VEVENT
    END:VCALENDAR
    """
end
