defmodule Tymeslot.CalendarGrid.ExchangeEventsTest do
  @moduledoc """
  Creating, editing and moving Exchange events on the dashboard calendar,
  against a stateful mailbox (`Tymeslot.ExchangeMailbox`): what the mailbox
  holds afterwards, and what the next sync makes of it.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  import Mox, only: [expect: 3, verify_on_exit!: 1]
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.ExchangeSyncStubs, only: [run: 1, grid_rows: 1, age_last_full_sync: 1]
  import Tymeslot.Factory

  @moduletag :calendar
  @moduletag :integrations
  @moduletag :integration

  alias Tymeslot.AccountLimits.SendingBudget
  alias Tymeslot.CalendarGrid.Changes
  alias Tymeslot.CalendarGrid.EventDeletion
  alias Tymeslot.CalendarGrid.UndeliveredUpdates
  alias Tymeslot.ExchangeCase
  alias Tymeslot.ExchangeMailbox
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.EventRole
  alias Tymeslot.Integrations.Calendar.Events
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries, as: Queries
  alias Tymeslot.Meetings.AttendeeNotifications
  alias Tymeslot.Meetings.AttendeeNotifications.Dispatcher
  alias Tymeslot.Meetings.AttendeeNotifications.Worker
  alias Tymeslot.Repo
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.SyncExchangeCalendarWorker

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)

    with_scoped_config(
      :tymeslot,
      :calendar_module,
      Tymeslot.Integrations.Calendar.Runtime.Operations
    )

    ExchangeCase.reset_breaker()

    user = insert(:user)
    mailbox = ExchangeMailbox.start()
    exchange = ExchangeMailbox.integration(user)
    insert(:profile, user: user, primary_calendar_integration_id: exchange.id)

    day = Date.add(Date.utc_today(), 10)
    %{user: user, mailbox: mailbox, exchange: exchange, day: day}
  end

  describe "editing an event the sync brought" do
    setup ctx do
      id =
        ExchangeMailbox.put(ctx.mailbox, %{
          "Subject" => "Review",
          "Body" => "Bring the figures",
          "Location" => "Room 1",
          "LegacyFreeBusyStatus" => "OOF",
          "ReminderIsSet" => "true",
          "ReminderMinutesBeforeStart" => "15",
          "Start" => iso(ctx.day, 9),
          "End" => iso(ctx.day, 10)
        })

      :ok = run(ctx.exchange)
      [event] = grid_rows(ctx.exchange)
      %{id: id, event: event}
    end

    test "a rename reaches the item and changes nothing else", ctx do
      before = ExchangeMailbox.items(ctx.mailbox)[ctx.id]

      assert {:ok, _updated} =
               Changes.update_event(ctx.user.id, ctx.event, %{summary: "Budget review"})

      assert ExchangeMailbox.items(ctx.mailbox)[ctx.id] == %{
               before
               | "Subject" => "Budget review"
             }
    end

    test "renaming one occurrence of a series changes nothing else either", ctx do
      ExchangeMailbox.change(ctx.mailbox, ctx.id, %{"CalendarItemType" => "Occurrence"})
      :ok = ctx.exchange |> Repo.reload!() |> age_last_full_sync() |> run()
      [event] = grid_rows(ctx.exchange)
      assert event.uid == ctx.id
      before = ExchangeMailbox.items(ctx.mailbox)[ctx.id]

      assert {:ok, _updated} = Changes.update_event(ctx.user.id, event, %{summary: "Renamed"})
      assert ExchangeMailbox.items(ctx.mailbox)[ctx.id] == %{before | "Subject" => "Renamed"}
    end

    test "a cleared place is cleared with a delete, never an empty element", ctx do
      assert {:ok, _updated} = Changes.update_event(ctx.user.id, ctx.event, %{location: nil})

      assert %{"Location" => "", "Body" => "Bring the figures"} =
               ExchangeMailbox.items(ctx.mailbox)[ctx.id]

      assert [request] = ExchangeMailbox.requests(ctx.mailbox, "UpdateItem")
      assert request =~ ~s(<t:DeleteItemField><t:FieldURI FieldURI="calendar:Location"/>)
    end

    test "a colour, which Exchange does not hold, is saved without a request", ctx do
      assert {:ok, _updated} = Changes.update_event(ctx.user.id, ctx.event, %{colour: "grape"})
      assert ExchangeMailbox.requests(ctx.mailbox, "UpdateItem") == []
    end

    test "notes the calendar does not show are not replaced", ctx do
      assert {:error, %{reason: :notes_not_synced, retry: :not_queued}} =
               Changes.update_event(ctx.user.id, ctx.event, %{description: "Mine"})

      assert ExchangeMailbox.items(ctx.mailbox)[ctx.id]["Body"] == "Bring the figures"
    end

    test "notes are written to an event that has none, and can be changed again", ctx do
      ExchangeMailbox.change(ctx.mailbox, ctx.id, %{"Body" => ""})

      assert {:ok, updated} =
               Changes.update_event(ctx.user.id, ctx.event, %{description: "Mine"})

      assert {:ok, _updated} = Changes.update_event(ctx.user.id, updated, %{description: "Ours"})
      assert ExchangeMailbox.items(ctx.mailbox)[ctx.id]["Body"] == "Ours"

      assert {:ok, _updated} = Changes.update_event(ctx.user.id, updated, %{description: nil})
      assert ExchangeMailbox.items(ctx.mailbox)[ctx.id]["Body"] == ""
    end

    test "a change of notes that fails leaves the item as it was", ctx do
      ExchangeMailbox.change(ctx.mailbox, ctx.id, %{"Body" => ""})
      {:ok, updated} = Changes.update_event(ctx.user.id, ctx.event, %{description: "Mine"})
      ExchangeMailbox.refuse(ctx.mailbox, "GetItem", "ErrorServerBusy")

      assert {:error, %{retry: :not_queued}} =
               Changes.update_event(ctx.user.id, updated, %{description: "Ours"})

      assert ExchangeMailbox.items(ctx.mailbox)[ctx.id]["Body"] == "Mine"
    end

    test "a video link is added to the notes, not put in their place", ctx do
      url = "https://video.example.com/room"

      video =
        insert(:video_integration,
          user: ctx.user,
          provider: "custom",
          custom_meeting_url: url
        )

      assert {:ok, ^url} = Changes.change_event_video(ctx.user.id, ctx.event, video.id)

      notes = ExchangeMailbox.items(ctx.mailbox)[ctx.id]["Body"]
      assert notes == "Bring the figures\n\nJoin video call: #{url}"

      # What the grid shows from here on, and so what the next edit starts from.
      assert Changes.changed_event(ctx.user.id, ctx.event, video.id, url).description == notes
    end

    test "notes written as HTML, as Outlook's are, get the video link where they show", ctx do
      ExchangeMailbox.change(ctx.mailbox, ctx.id, %{
        "Body" => "",
        "HtmlBody" => "&lt;p&gt;Bring the figures&lt;/p&gt;"
      })

      assert {:error, %{reason: :notes_not_synced}} =
               Changes.update_event(ctx.user.id, ctx.event, %{description: "Mine"})

      url = "https://video.example.com/room"

      video =
        insert(:video_integration, user: ctx.user, provider: "custom", custom_meeting_url: url)

      assert {:ok, ^url} = Changes.change_event_video(ctx.user.id, ctx.event, video.id)

      assert %{"Body" => "Bring the figures" <> _link, "HtmlBody" => html} =
               ExchangeMailbox.items(ctx.mailbox)[ctx.id]

      assert html =~ "Bring the figures"
      assert html =~ url
    end

    test "a new time blocks at once, and only there once synced", ctx do
      ExchangeMailbox.change(ctx.mailbox, ctx.id, %{"LegacyFreeBusyStatus" => "Busy"})
      changes = %{start_at: at(ctx.day, 14), end_at: at(ctx.day, 15)}
      assert {:ok, _updated} = Changes.update_event(ctx.user.id, ctx.event, changes)
      assert at(ctx.day, 14) in busy_starts(ctx)

      :ok = ctx.exchange |> Repo.reload!() |> run()
      assert busy_starts(ctx) == [at(ctx.day, 14)]
    end

    test "what takes it off its old time asks for the sync that frees it", ctx do
      assert {:ok, _updated} = Changes.update_event(ctx.user.id, ctx.event, %{summary: "Renamed"})
      refute_enqueued(sync_job(ctx))

      for write <- [
            &Changes.update_event(&1, &2, %{start_at: at(ctx.day, 14), end_at: at(ctx.day, 15)}),
            &Changes.update_event(&1, &2, %{transparency: "transparent"}),
            &EventDeletion.delete_event/2
          ] do
        assert {:ok, _written} = write.(ctx.user.id, ctx.event)
        assert_enqueued(sync_job(ctx))
        Repo.delete_all(Oban.Job)
      end
    end

    test "guests added to it outlast a sync", ctx do
      guests = [%{email: "guest@example.com"}]
      assert {:ok, _updated} = Changes.update_event(ctx.user.id, ctx.event, %{attendees: guests})

      for age <- [&Function.identity/1, &age_last_full_sync/1] do
        ExchangeMailbox.change(ctx.mailbox, ctx.id, %{"Location" => "Room 2"})
        :ok = ctx.exchange |> Repo.reload!() |> age.() |> run()

        assert [%{id: id, attendees: [%{"email" => "guest@example.com"}]}] =
                 grid_rows(ctx.exchange)

        assert id == ctx.event.id
      end
    end
  end

  describe "the guests of an event created on the calendar" do
    setup ctx do
      # Charged as the calendar surface charges the guests of a new event.
      :ok = SendingBudget.charge(ctx.user.id, ["guest@example.com"])
      %{event: event} = create_on_grid(ctx, %{attendees: ["guest@example.com"]})
      assert [%{"ical_uid" => "item-1", "method" => "request"}] = invitations()
      %{event: event}
    end

    test "are told of a change made before a sync, under the invitation's UID", ctx do
      changes = %{start_at: at(ctx.day, 14), end_at: at(ctx.day, 15)}
      assert {:ok, _updated} = Changes.update_event(ctx.user.id, ctx.event, changes)
      {:ok, :scheduled} = Dispatcher.schedule_update(ctx.event.id, :provider_calendar_event)

      for age <- [&Function.identity/1, &age_last_full_sync/1],
          do: :ok = ctx.exchange |> Repo.reload!() |> age.() |> run()

      [job] = all_enqueued(worker: Worker)
      assert :ok = perform_job(Worker, job.args)

      assert_enqueued(
        worker: EmailWorker,
        args: %{event_uid: "ical-1", ical_uid: "item-1", attendee_emails: ["guest@example.com"]}
      )
    end

    test "are told the notes as the server has them, which a sync does not read", ctx do
      notes = "Bring the figures"
      assert {:ok, event} = Changes.update_event(ctx.user.id, ctx.event, %{description: notes})
      assert %{description: ^notes} = told(event)

      :ok = run(ctx.exchange)
      assert [%{description: nil} = event] = grid_rows(ctx.exchange)
      assert {:ok, event} = Changes.update_event(ctx.user.id, event, %{location: "Room 2"})
      assert %{description: ^notes, changes: [{:location, _before, "Room 2"}]} = told(event)

      ExchangeMailbox.change(ctx.mailbox, "item-1", %{"Body" => "Bring nothing"})

      assert %{changes: [{:description, ^notes, "Bring nothing"}]} = told(event)

      # Notes that cannot be read are the ones they were last told.
      assert {:ok, event} = Changes.update_event(ctx.user.id, event, %{location: "Room 3"})
      ExchangeMailbox.refuse(ctx.mailbox, "GetItem", "ErrorServerBusy")

      assert %{description: "Bring nothing", changes: [{:location, "Room 2", "Room 3"}]} =
               told(event)
    end

    test "are invited with the notes as the server has them", ctx do
      ExchangeMailbox.change(ctx.mailbox, "item-1", %{"Body" => "Bring the figures"})
      :ok = run(ctx.exchange)
      [event] = grid_rows(ctx.exchange)
      Repo.delete_all(Oban.Job)

      guests = event.attendees ++ [%{"email" => "late@example.com"}]
      assert {:ok, updated} = Changes.update_event(ctx.user.id, event, %{attendees: guests})

      assert %{added: {:ok, :sent}} =
               AttendeeNotifications.membership_changed(event, updated, ctx.user.id)

      assert %{description: "Bring the figures"} = deliver(:send_calendar_invitation)
    end

    test "are told of its deletion after a sync, under the invitation's UID", ctx do
      :ok = run(ctx.exchange)
      assert [%{uid: "ical-1"} = event] = grid_rows(ctx.exchange)
      assert EventDeletion.notice(ctx.user.id, event) == {:notifies, {:attendees, 1}}

      assert {:ok, %{attendees_notified: :sent}} =
               EventDeletion.delete_event(ctx.user.id, event, :occurrence, notify_attendees: true)

      assert [%{"ical_uid" => "item-1", "attendee_email" => "guest@example.com"}] =
               Enum.filter(invitations(), &(&1["method"] == "cancel"))
    end

    test "are kept from a leftover double, with what they were last told", ctx do
      insert(:provider_calendar_event,
        calendar_integration: ctx.exchange,
        provider: "exchange",
        role: EventRole.display_only(),
        uid: "ical-1",
        provider_event_id: "item-1"
      )

      told = %{"title" => "Lunch"}
      {:ok, _row} = Queries.update_notification_baseline(ctx.event, told, 2)
      :ok = UndeliveredUpdates.note_delivery(ctx.exchange.id, "item-1", "guest@example.com", :no)

      :ok = run(ctx.exchange)

      assert [%{uid: "ical-1", last_notified_state: ^told, ical_sequence: 2} = row] =
               grid_rows(ctx.exchange)

      assert row.id == ctx.event.id
      assert [%{"email" => "guest@example.com"}] = row.attendees

      assert UndeliveredUpdates.list_for_event(ctx.user.id, ctx.exchange.id, "ical-1") ==
               ["guest@example.com"]
    end
  end

  describe "an event created on the calendar" do
    test "blocks at once, then follows the mailbox under one row", ctx do
      %{event: event} = create_on_grid(ctx, %{description: "Agenda"})
      assert busy_starts(ctx) == [at(ctx.day, 9)]

      {:ok, _override} =
        Calendar.set_event_colour(ctx.user.id, {:external, ctx.exchange.id, event.uid}, "grape")

      :ok = run(ctx.exchange)
      assert [%{uid: "ical-1"} = row] = grid_rows(ctx.exchange)
      assert row.role == EventRole.display_only()
      assert row.created_by_tymeslot
      assert Map.values(Calendar.overrides_for(ctx.user.id)) == ["grape"]

      ExchangeMailbox.change(ctx.mailbox, event.provider_event_id, %{
        "Start" => iso(ctx.day, 16),
        "End" => iso(ctx.day, 17)
      })

      :ok = ctx.exchange |> Repo.reload!() |> run()
      assert busy_starts(ctx) == [at(ctx.day, 16)]
      assert [%{uid: "ical-1"}] = grid_rows(ctx.exchange)
    end

    test "is taken over by an incremental sync too, and keeps its video", ctx do
      :ok = run_first_sync(ctx)
      url = "https://video.example.com/room"

      video =
        insert(:video_integration, user: ctx.user, provider: "custom", custom_meeting_url: url)

      create_on_grid(ctx, %{video_integration_id: video.id})

      for age <- [&Function.identity/1, &age_last_full_sync/1] do
        :ok = ctx.exchange |> Repo.reload!() |> age.() |> run()

        assert [%{uid: "ical-2"} = row] =
                 Enum.filter(grid_rows(ctx.exchange), &(&1.summary == "Lunch"))

        assert {row.video_link, row.video_integration_id} == {url, video.id}
        assert row.role == EventRole.display_only()
      end
    end

    # Rows cached before 1.56 may sit under the item id beside the synced one.
    test "a leftover double is dropped and stops blocking", ctx do
      %{event: event} = create_on_grid(ctx, %{})

      insert(:provider_calendar_event,
        calendar_integration: ctx.exchange,
        provider: "exchange",
        role: EventRole.display_only(),
        uid: "ical-1",
        provider_event_id: event.provider_event_id
      )

      ExchangeMailbox.change(ctx.mailbox, event.provider_event_id, %{
        "Start" => iso(ctx.day, 16),
        "End" => iso(ctx.day, 17)
      })

      :ok = run(ctx.exchange)
      assert [%{uid: "ical-1"}] = grid_rows(ctx.exchange)
      assert busy_starts(ctx) == [at(ctx.day, 16)]
    end

    test "goes to the calendar chosen, and blocks nothing in one that never does", ctx do
      %{event: event} = create_on_grid(ctx, %{calendar_id: "second-folder"})
      assert busy_starts(ctx) == []

      changes = %{start_at: at(ctx.day, 14), end_at: at(ctx.day, 15)}
      assert {:ok, _updated} = Changes.update_event(ctx.user.id, event, changes)
      assert busy_starts(ctx) == []

      assert ExchangeMailbox.items(ctx.mailbox)[event.provider_event_id].folder == "second-folder"
      assert event.provider_calendar_id == "second-folder"
    end

    test "in another person's calendar blocks at once, until their mailbox is read", ctx do
      exchange = ExchangeMailbox.share(ctx.mailbox, ctx.exchange, "alex@example.com", "alex-cal")
      :ok = run_first_sync(%{ctx | exchange: exchange})

      %{event: event} = create_on_grid(ctx, %{calendar_id: "alex-cal"})
      assert ExchangeMailbox.items(ctx.mailbox)[event.provider_event_id].folder == "alex-cal"
      assert busy_starts(ctx) == [at(ctx.day, 7), at(ctx.day, 9)]

      ExchangeMailbox.change(ctx.mailbox, event.provider_event_id, %{
        "Start" => iso(ctx.day, 16),
        "End" => iso(ctx.day, 17)
      })

      :ok = exchange |> Repo.reload!() |> run()
      assert busy_starts(ctx) == [at(ctx.day, 7), at(ctx.day, 16)]
    end

    test "keeps its length when it is all-day", ctx do
      %{event: event} =
        create_on_grid(ctx, %{all_day: true}, {ctx.day, Date.add(ctx.day, 1)})

      assert ExchangeMailbox.items(ctx.mailbox)[event.provider_event_id]["End"] ==
               iso(Date.add(ctx.day, 1), 0)
    end
  end

  describe "moving an Exchange event to another account" do
    setup ctx do
      id =
        ExchangeMailbox.put(ctx.mailbox, %{
          "Subject" => "Review",
          "Body" => "Bring the figures &amp; notes",
          "Start" => iso(ctx.day, 9),
          "End" => iso(ctx.day, 10)
        })

      :ok = run(ctx.exchange)
      [event] = grid_rows(ctx.exchange)
      %{id: id, event: event, other: ExchangeMailbox.integration(ctx.user)}
    end

    test "carries its notes and removes the original", ctx do
      assert {:ok, %{integration_id: _id} = moved} =
               Changes.move_event(ctx.user.id, ctx.event, %{integration: ctx.other})

      refute Map.has_key?(moved, :source)

      assert [{id, %{"Body" => "Bring the figures &amp; notes"}}] =
               Enum.to_list(ExchangeMailbox.items(ctx.mailbox))

      assert id != ctx.id
    end

    test "carries notes written as HTML", ctx do
      ExchangeMailbox.change(ctx.mailbox, ctx.id, %{
        "Body" => "",
        "HtmlBody" => "&lt;p&gt;Bring the figures&lt;/p&gt;"
      })

      assert {:ok, _moved} =
               Changes.move_event(ctx.user.id, ctx.event, %{integration: ctx.other})

      assert [%{"Body" => "Bring the figures"}] = Map.values(ExchangeMailbox.items(ctx.mailbox))
    end

    test "is refused when the notes cannot be read", ctx do
      ExchangeMailbox.refuse(ctx.mailbox, "GetItem", "ErrorServerBusy")

      assert {:error, _reason} =
               Changes.move_event(ctx.user.id, ctx.event, %{integration: ctx.other})

      assert Map.keys(ExchangeMailbox.items(ctx.mailbox)) == [ctx.id]
    end
  end

  # What the guests are told of the changes to `event` since the last time.
  defp told(event) do
    Repo.delete_all(Oban.Job)

    assert :ok =
             perform_job(Worker, %{
               "event_id" => event.id,
               "kind" => "provider_calendar_event",
               "action" => "update"
             })

    deliver(:send_event_update_notification)
  end

  # Runs the one email job and answers the details the email is written from.
  defp deliver(email) do
    test = self()

    expect(Tymeslot.EmailServiceMock, email, fn _address, details ->
      send(test, {:details, details})
      {:ok, :sent}
    end)

    assert [job] = all_enqueued(worker: EmailWorker)
    assert :ok = perform_job(EmailWorker, job.args)
    assert_received {:details, details}
    details
  end

  defp sync_job(ctx),
    do: [
      worker: SyncExchangeCalendarWorker,
      args: %{calendar_integration_id: ctx.exchange.id}
    ]

  defp invitations do
    for %{args: %{"attendee_email" => _email} = args} <- all_enqueued(worker: EmailWorker),
        do: args
  end

  defp run_first_sync(ctx) do
    ExchangeMailbox.put(ctx.mailbox, %{
      "Subject" => "Earlier",
      "Start" => iso(ctx.day, 7),
      "End" => iso(ctx.day, 8)
    })

    run(ctx.exchange)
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
  defp iso(day, hour), do: day |> at(hour) |> DateTime.to_iso8601()
end
