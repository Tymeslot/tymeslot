defmodule Tymeslot.Integrations.Calendar.ExchangeIntegrationTest do
  @moduledoc """
  Live integration test against an EWS server: what it makes of the events the
  dashboard calendar creates, edits and moves, and of a booking's.
  `Tymeslot.ExchangeMailbox` answers the same journeys from rules written down
  by hand; this is what those rules are checked against.

  grommunio is the open-source server to run it on, from
  <https://github.com/grommunio/gromox-container>: `gromox-core` and
  `gromox-db` are enough, with `ENABLE_CHAT`, `ENABLE_FILES`, `ENABLE_OFFICE`
  and `ENABLE_ARCHIVE` set to `false`. The container needs an IPv6 network, or
  its web process cannot reach the mailbox store. Where nothing listens on port
  5000 in it, the store is not running: start `/usr/libexec/gromox/istore`
  there. Give the test a mailbox of its own, since **every event in it is
  deleted**:

      grommunio-admin domain create -u 10 tymeslot.test
      grommunio-admin user create --alias "" testuser@tymeslot.test
      grommunio-admin passwd -p <password> testuser@tymeslot.test

  Run with:

      EWS_TEST_URL=https://127.0.0.1:8443/EWS/Exchange.asmx \\
      EWS_TEST_USER=testuser@tymeslot.test EWS_TEST_PASSWORD=<password> \\
      mix test test/tymeslot/integrations/calendar/exchange_integration_test.exs --include calendar_integration
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  import SweetXml, only: [sigil_x: 2]
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.ExchangeSyncStubs, only: [run: 1, grid_rows: 1, age_last_full_sync: 1]
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.CalendarGrid.Changes
  alias Tymeslot.ExchangeCase
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.Events
  alias Tymeslot.Integrations.Calendar.Exchange.Client
  alias Tymeslot.Integrations.Calendar.Exchange.ClientConfig
  alias Tymeslot.Integrations.Calendar.Exchange.ItemNotes
  alias Tymeslot.Integrations.Calendar.Exchange.Provider
  alias Tymeslot.Integrations.Calendar.Exchange.Soap
  alias Tymeslot.Integrations.Calendar.Exchange.Writes
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Meetings.AttendeeNotifications.LastNotifiedState
  alias Tymeslot.Meetings.AttendeeNotifications.Worker
  alias Tymeslot.Meetings.CalendarEventSync
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.SuiteConfig
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.SyncExchangeCalendarWorker

  @moduletag :calendar_integration
  @moduletag skip: SuiteConfig.unless_included(:calendar_integration)
  @moduletag :calendar
  @moduletag :integrations

  @second_calendar "Tymeslot second"

  setup do
    # Test mode defaults `:http_client_module` to a Mox mock and routes Req
    # through a test plug; a live server needs the real client on both counts.
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, nil)

    with_scoped_config(
      :tymeslot,
      :calendar_module,
      Tymeslot.Integrations.Calendar.Runtime.Operations
    )

    url = System.fetch_env!("EWS_TEST_URL")
    ExchangeCase.reset_breaker(url)

    config =
      ClientConfig.new(%{
        base_url: url,
        username: System.fetch_env!("EWS_TEST_USER"),
        password: System.fetch_env!("EWS_TEST_PASSWORD"),
        verify_ssl: false
      })

    calendars = empty_calendars(config)
    user = insert(:user)
    exchange = insert_exchange(user, config, calendars)
    insert(:profile, user: user, primary_calendar_integration_id: exchange.id)

    %{
      config: config,
      calendars: calendars,
      user: user,
      exchange: exchange,
      day: Date.add(Date.utc_today(), 10)
    }
  end

  describe "editing an event the sync brought" do
    setup :synced_event

    test "a rename changes nothing else", ctx do
      before = item(ctx.config, ctx.id)
      assert %{status: "OOF", location: "Room 1", reminder: "15"} = before
      assert before.body =~ "Bring the figures"

      assert {:ok, _updated} =
               Changes.update_event(ctx.user.id, ctx.event, %{summary: "Budget review"})

      assert item(ctx.config, ctx.id) == %{before | subject: "Budget review"}
    end

    test "a cleared place is cleared on the server", ctx do
      before = item(ctx.config, ctx.id)
      assert {:ok, _updated} = Changes.update_event(ctx.user.id, ctx.event, %{location: nil})
      assert item(ctx.config, ctx.id) == %{before | location: nil}
    end

    test "notes the calendar does not show are not replaced", ctx do
      assert {:error, %{reason: :notes_not_synced}} =
               Changes.update_event(ctx.user.id, ctx.event, %{description: "Mine"})

      assert item(ctx.config, ctx.id).body =~ "Bring the figures"
    end

    test "a new time moves the busy time and leaves the rest", ctx do
      before = item(ctx.config, ctx.id)
      changes = %{start_at: at(ctx.day, 14), end_at: at(ctx.day, 15)}
      assert {:ok, _updated} = Changes.update_event(ctx.user.id, ctx.event, changes)

      assert Map.drop(item(ctx.config, ctx.id), [:start, :end]) ==
               Map.drop(before, [:start, :end])

      :ok = ctx.exchange |> Repo.reload!() |> run()
      assert busy_starts(ctx) == [at(ctx.day, 14)]
    end

    test "a video link is added to the notes", ctx do
      url = "https://video.example.com/room"

      video =
        insert(:video_integration, user: ctx.user, provider: "custom", custom_meeting_url: url)

      assert {:ok, ^url} = Changes.change_event_video(ctx.user.id, ctx.event, video.id)

      body = item(ctx.config, ctx.id).body
      assert body =~ "Bring the figures"
      assert body =~ url
    end

    test "its notes are cleared in every form the server holds", ctx do
      assert {:ok, "Bring the figures & notes"} = ItemNotes.fetch(ctx.config, ctx.id)
      assert :ok = Writes.update_item(ctx.config, ctx.id, %{description: nil})
      assert {:ok, nil} = ItemNotes.fetch(ctx.config, ctx.id)
    end

    test "a move to another account carries the notes and removes the original", ctx do
      other = insert_exchange(ctx.user, ctx.config, ctx.calendars)

      assert {:ok, moved} =
               Changes.move_event(ctx.user.id, ctx.event, %{integration: other})

      refute Map.has_key?(moved, :source)

      assert [copy] = item_ids(ctx.config, ctx.calendars)
      assert copy != ctx.id
      assert item(ctx.config, copy).body =~ "Bring the figures & notes"
    end
  end

  describe "an event created on the calendar" do
    test "has its notes cleared on the server when they are emptied", ctx do
      %{event: event} = create_on_grid(ctx, %{description: "Agenda"})
      assert item(ctx.config, event.provider_event_id).body =~ "Agenda"

      assert {:ok, _updated} = Changes.update_event(ctx.user.id, event, %{description: nil})
      assert item(ctx.config, event.provider_event_id).body in [nil, ""]
    end

    test "follows the mailbox under one row once synced", ctx do
      %{event: event} = create_on_grid(ctx, %{})
      assert busy_starts(ctx) == [at(ctx.day, 9)]
      :ok = run(ctx.exchange)

      :ok =
        Writes.update_item(ctx.config, event.provider_event_id, %{
          start_time: at(ctx.day, 16),
          end_time: at(ctx.day, 17)
        })

      for age <- [&Function.identity/1, &age_last_full_sync/1] do
        :ok = ctx.exchange |> Repo.reload!() |> age.() |> run()
        assert busy_starts(ctx) == [at(ctx.day, 16)]
        assert [%{summary: "Lunch"} = row] = grid_rows(ctx.exchange)
        assert row.uid != event.uid
      end
    end

    test "goes to the calendar chosen", ctx do
      second = Enum.find(ctx.calendars, &(&1.name == @second_calendar))
      %{event: event} = create_on_grid(ctx, %{calendar_id: second.id})
      assert item_ids(ctx.config, [second]) == [event.provider_event_id]
    end

    test "keeps its length when it is all-day", ctx do
      create_on_grid(ctx, %{all_day: true}, {ctx.day, Date.add(ctx.day, 1)})
      :ok = run(ctx.exchange)

      assert [row] = grid_rows(ctx.exchange)
      assert {row.start_date, row.end_date} == {ctx.day, Date.add(ctx.day, 1)}
    end
  end

  describe "a booking" do
    setup ctx do
      meeting =
        insert(:meeting,
          organizer_user_id: ctx.user.id,
          start_time: at(ctx.day, 9),
          end_time: at(ctx.day, 10)
        )

      :ok = CalendarEventSync.create(meeting.id, 1)
      :ok = run(ctx.exchange)
      %{meeting: Repo.reload!(meeting)}
    end

    test "is recognised as its own busy time", ctx do
      assert busy_beside(ctx, ctx.meeting) == []
    end

    test "is not taken for another event's, listed or an occurrence of a series", ctx do
      create_daily_series(ctx, Date.add(ctx.day, -2))
      :ok = ctx.exchange |> Repo.reload!() |> age_last_full_sync() |> run()
      assert busy_beside(ctx, ctx.meeting) == [at(ctx.day, 9)]
    end

    # As after a create whose answer was lost: the item is there, and the
    # booking does not know it.
    test "is found again by the property its create marked it with", ctx do
      item_id = ctx.meeting.provider_event_id

      ctx.meeting
      |> Changeset.change(
        provider_event_id: nil,
        start_time: at(ctx.day, 14),
        end_time: at(ctx.day, 15)
      )
      |> Repo.update!()

      assert :ok = CalendarEventSync.create(ctx.meeting.id, 1)
      assert Repo.reload!(ctx.meeting).provider_event_id == item_id
      :ok = ctx.exchange |> Repo.reload!() |> run()
      assert busy_starts(ctx) == [at(ctx.day, 14)]
    end

    test "gives back the time it leaves at the sync it asks for", ctx do
      ctx.meeting
      |> Changeset.change(start_time: at(ctx.day, 14), end_time: at(ctx.day, 15))
      |> Repo.update!()

      Repo.delete_all(Oban.Job)
      assert :ok = CalendarEventSync.update(ctx.meeting.id, 1)
      assert [%{args: args}] = all_enqueued(worker: SyncExchangeCalendarWorker)
      assert :ok = perform_job(SyncExchangeCalendarWorker, args)
      assert busy_starts(ctx) == [at(ctx.day, 14)]
    end
  end

  test "guests are told the notes a sync does not read", ctx do
    notes = "Bring the figures\n\nand  the notes"
    fields = %{description: notes, attendees: ["guest@example.com"]}
    %{event: event} = create_on_grid(ctx, fields)
    guests = [%{email: "guest@example.com"}]
    told = LastNotifiedState.serialise(%{title: "Lunch", description: notes}, guests)
    {:ok, _row} = ProviderCalendarEventQueries.update_notification_baseline(event, told, 1)
    :ok = run(ctx.exchange)
    assert [%{description: nil} = synced] = grid_rows(ctx.exchange)
    assert {:ok, _updated} = Changes.update_event(ctx.user.id, synced, %{location: "Room 2"})

    args = %{"event_id" => event.id, "kind" => "provider_calendar_event", "action" => "update"}
    Repo.delete_all(Oban.Job)
    assert :ok = perform_job(Worker, args)
    assert [%{args: email}] = all_enqueued(worker: EmailWorker)
    assert email["event_description"] == notes
    assert email["before_description"] == notes
  end

  defp busy_beside(ctx, meeting) do
    {:ok, events} = Events.get_events_for_range_fresh(ctx.user.id, ctx.day, ctx.day)

    for event <- ExternalCalendar.reject_calendar_event_mirrors(events, meeting),
        do: DateTime.truncate(event.start_time, :second)
  end

  defp create_daily_series(ctx, first_day) do
    call!(ctx.config, """
    <m:CreateItem SendMeetingInvitations="SendToNone">
      <m:SavedItemFolderId><t:DistinguishedFolderId Id="calendar"/></m:SavedItemFolderId>
      <m:Items>
        <t:CalendarItem>
          <t:Subject>Stand-up</t:Subject>
          <t:Start>#{DateTime.to_iso8601(at(first_day, 9))}</t:Start>
          <t:End>#{DateTime.to_iso8601(at(first_day, 10))}</t:End>
          <t:LegacyFreeBusyStatus>Busy</t:LegacyFreeBusyStatus>
          <t:Recurrence>
            <t:DailyRecurrence><t:Interval>1</t:Interval></t:DailyRecurrence>
            <t:NumberedRecurrence>
              <t:StartDate>#{first_day}</t:StartDate>
              <t:NumberOfOccurrences>4</t:NumberOfOccurrences>
            </t:NumberedRecurrence>
          </t:Recurrence>
        </t:CalendarItem>
      </m:Items>
    </m:CreateItem>
    """)
  end

  # An event as Outlook leaves one: an HTML body, and a status Tymeslot itself
  # never writes.
  defp synced_event(ctx) do
    doc =
      call!(ctx.config, """
      <m:CreateItem SendMeetingInvitations="SendToNone">
        <m:SavedItemFolderId><t:DistinguishedFolderId Id="calendar"/></m:SavedItemFolderId>
        <m:Items>
          <t:CalendarItem>
            <t:Subject>Review</t:Subject>
            <t:Body BodyType="HTML">&lt;html&gt;&lt;body&gt;&lt;p&gt;Bring the figures &amp;amp; notes&lt;/p&gt;&lt;/body&gt;&lt;/html&gt;</t:Body>
            <t:ReminderIsSet>true</t:ReminderIsSet>
            <t:ReminderMinutesBeforeStart>15</t:ReminderMinutesBeforeStart>
            <t:Start>#{DateTime.to_iso8601(at(ctx.day, 9))}</t:Start>
            <t:End>#{DateTime.to_iso8601(at(ctx.day, 10))}</t:End>
            <t:LegacyFreeBusyStatus>OOF</t:LegacyFreeBusyStatus>
            <t:Location>Room 1</t:Location>
          </t:CalendarItem>
        </m:Items>
      </m:CreateItem>
      """)

    :ok = run(ctx.exchange)
    [event] = grid_rows(ctx.exchange)
    %{id: Soap.text(doc, ~x"//t:ItemId/@Id"), event: event}
  end

  defp insert_exchange(user, config, calendars) do
    main = Enum.find(calendars, & &1.primary)

    insert(:calendar_integration,
      user: user,
      provider: "exchange",
      base_url: config.base_url,
      username_encrypted: Encryption.encrypt(config.username),
      password_encrypted: Encryption.encrypt(config.password),
      provider_account_email: config.username,
      verify_ssl: false,
      default_booking_calendar_id: main.id,
      calendar_list:
        for calendar <- calendars do
          %CalendarEntry{
            id: calendar.id,
            name: calendar.name,
            selected: true,
            read_only: false,
            primary: calendar.primary
          }
        end
    )
  end

  # The mailbox's calendars, emptied, with a second one among them.
  defp empty_calendars(config) do
    {:ok, calendars} = Provider.discover_calendars(config)

    if Enum.any?(calendars, &(&1.name == @second_calendar)) do
      for id <- item_ids(config, calendars), do: :ok = Writes.delete_item(config, id)
      calendars
    else
      call!(config, """
      <m:CreateFolder>
        <m:ParentFolderId><t:DistinguishedFolderId Id="calendar"/></m:ParentFolderId>
        <m:Folders>
          <t:CalendarFolder><t:DisplayName>#{@second_calendar}</t:DisplayName></t:CalendarFolder>
        </m:Folders>
      </m:CreateFolder>
      """)

      empty_calendars(config)
    end
  end

  defp item_ids(config, calendars) do
    Enum.flat_map(calendars, fn calendar ->
      config
      |> call!("""
      <m:FindItem Traversal="Shallow">
        <m:ItemShape><t:BaseShape>IdOnly</t:BaseShape></m:ItemShape>
        <m:ParentFolderIds><t:FolderId Id="#{calendar.id}"/></m:ParentFolderIds>
      </m:FindItem>
      """)
      |> Soap.xpath(~x"//t:CalendarItem/t:ItemId/@Id"ls)
    end)
  end

  defp item(config, id) do
    fields =
      Enum.map_join(
        ~w(item:Subject item:Body calendar:Location calendar:LegacyFreeBusyStatus
           item:ReminderIsSet item:ReminderMinutesBeforeStart calendar:Start calendar:End
           calendar:IsAllDayEvent),
        &~s(<t:FieldURI FieldURI="#{&1}"/>)
      )

    doc =
      call!(config, """
      <m:GetItem>
        <m:ItemShape>
          <t:BaseShape>IdOnly</t:BaseShape>
          <t:AdditionalProperties>#{fields}</t:AdditionalProperties>
        </m:ItemShape>
        <m:ItemIds><t:ItemId Id="#{id}"/></m:ItemIds>
      </m:GetItem>
      """)

    %{
      subject: Soap.text(doc, ~x"//t:Subject/text()"),
      body: Soap.text(doc, ~x"//t:Body/text()"),
      location: Soap.text(doc, ~x"//t:Location/text()"),
      status: Soap.text(doc, ~x"//t:LegacyFreeBusyStatus/text()"),
      reminder_set: Soap.text(doc, ~x"//t:ReminderIsSet/text()"),
      reminder: Soap.text(doc, ~x"//t:ReminderMinutesBeforeStart/text()"),
      start: Soap.text(doc, ~x"//t:Start/text()"),
      end: Soap.text(doc, ~x"//t:End/text()"),
      all_day: Soap.text(doc, ~x"//t:IsAllDayEvent/text()")
    }
  end

  defp call!(config, request) do
    {:ok, doc} = Client.call(config, request)
    assert Soap.text(doc, ~x"//m:ResponseCode/text()") == "NoError"
    doc
  end

  defp create_on_grid(ctx, fields, span \\ nil) do
    {start_at, end_at} = span || {at(ctx.day, 9), at(ctx.day, 10)}
    creating = Map.merge(%{title: "Lunch", integration_id: ctx.exchange.id}, fields)

    assert {:ok, created} =
             Changes.create_event(ctx.user.id, %{
               creating: creating,
               start_at: start_at,
               end_at: end_at,
               timezone: "Etc/UTC"
             })

    created
  end

  defp busy_starts(ctx) do
    {:ok, events} = Events.get_events_for_range_fresh(ctx.user.id, ctx.day, ctx.day)

    events
    |> Enum.map(&DateTime.truncate(&1.start_time, :second))
    |> Enum.uniq()
    |> Enum.sort(DateTime)
  end

  defp at(day, hour), do: DateTime.new!(day, Time.new!(hour, 0, 0), "Etc/UTC")
end
