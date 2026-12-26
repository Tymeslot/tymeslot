defmodule Tymeslot.CalendarGrid.GuestCalendarJourneysTest do
  @moduledoc """
  A host changes the same event, or the same series, many times over in the
  grid, with a sync after each change. Whatever the changes before it did to the
  uids and addresses the calendar files the event under, each one has to leave
  the calendars of its guests, who import every attachment they are emailed
  (`Tymeslot.Test.GuestCalendars`), with exactly the entries they should have.

  A journey is a table of changes, each with what the guests then hold, and is
  the same with every provider.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :notifications
  @moduletag :emails
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.CalDAVServer
  alias Tymeslot.CalendarGrid
  alias Tymeslot.CalendarGrid.Changes
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Calendar.CalDAV.Sync, as: CalDAVSync
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.Google
  alias Tymeslot.Integrations.Calendar.Outlook
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Meetings.AttendeeNotifications
  alias Tymeslot.Meetings.AttendeeNotifications.MembershipWorker
  alias Tymeslot.Meetings.AttendeeNotifications.Worker
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.CalDAVAccountStub
  alias Tymeslot.Test.GuestCalendars
  alias Tymeslot.Test.RecurringGoogle
  alias Tymeslot.Test.RecurringOutlook
  alias Tymeslot.Workers.EmailWorker

  # Ann is a guest throughout; Ben comes and goes. A change names the date it is
  # made from by its days after the first start, and each entry a guest then has
  # is the {days, minutes} it starts after that.
  @event [
    {{:create, [:ann], nil}, ann: [{0, 0}]},
    {{:guests, 0, nil, [:ann, :ben]}, ann: [{0, 0}], ben: [{0, 0}]},
    {{:guests, 0, nil, [:ann]}, ann: [{0, 0}]},
    {{:guests, 0, nil, [:ann, :ben]}, ann: [{0, 0}], ben: [{0, 0}]},
    {{:shift, 0, nil, 60}, ann: [{0, 60}], ben: [{0, 60}]},
    {{:shift, 0, nil, 60}, ann: [{0, 120}], ben: [{0, 120}]},
    {{:shift, 0, nil, 1440}, ann: [{1, 120}], ben: [{1, 120}]},
    {{:move_calendar, 1}, ann: [{1, 120}], ben: [{1, 120}]},
    {{:repeat, 1, "FREQ=DAILY;COUNT=5"}, ann: [{1, 120}], ben: [{1, 120}]},
    {{:guests, 1, :all, [:ann]}, ann: [{1, 120}]},
    {{:guests, 1, :all, [:ann, :ben]}, ann: [{1, 120}], ben: [{1, 120}]},
    {{:shift, 1, :all, 60}, ann: [{1, 180}], ben: [{1, 180}]},
    {:stop_repeating, ann: [{1, 180}], ben: [{1, 180}]},
    {{:shift, 1, nil, 60}, ann: [{1, 240}], ben: [{1, 240}]},
    {{:guests, 1, nil, [:ann]}, ann: [{1, 240}]},
    {{:repeat, 1, "FREQ=DAILY;COUNT=5"}, ann: [{1, 240}]},
    {{:shift, 3, :this_only, 30}, ann: [{1, 240}, {3, 270}]},
    {{:shift, 1, :all, 1440}, ann: [{2, 240}, {4, 270}]},
    {{:shift, 4, :this_only, -30}, ann: [{2, 240}, {4, 240}]},
    {{:move_calendar, 2}, ann: [{2, 240}, {4, 240}]},
    {{:delete, 4, :occurrence}, ann: [{2, 240}]},
    {{:delete, 3, :series}, []}
  ]

  @series [
    {{:create, [:ann], "FREQ=DAILY;COUNT=8"}, ann: [{0, 0}]},
    {{:guests, 0, :all, [:ann, :ben]}, ann: [{0, 0}], ben: [{0, 0}]},
    {{:shift, 2, :this_only, 30}, ann: [{0, 0}, {2, 30}], ben: [{0, 0}, {2, 30}]},
    {{:guests, 0, :all, [:ann]}, ann: [{0, 0}, {2, 30}]},
    {{:guests, 0, :all, [:ann, :ben]}, ann: [{0, 0}, {2, 30}], ben: [{0, 0}]},
    {{:shift, 3, :all, 60}, ann: [{0, 60}, {2, 90}, {3, 60}], ben: [{0, 60}, {3, 60}]},
    {{:shift, 3, :all, 60}, ann: [{0, 120}, {2, 150}, {3, 120}], ben: [{0, 120}, {3, 120}]},
    {{:shift, 2, :this_only, -30},
     ann: [{0, 120}, {2, 120}, {3, 120}], ben: [{0, 120}, {2, 120}, {3, 120}]},
    {{:shift, 1, :all, 1440},
     ann: [{1, 120}, {2, 120}, {3, 120}, {4, 120}], ben: [{1, 120}, {2, 120}, {3, 120}, {4, 120}]},
    {{:guests, 4, :this_only, [:ann]},
     ann: [{1, 120}, {2, 120}, {3, 120}, {4, 120}], ben: [{1, 120}, {2, 120}, {3, 120}]},
    {{:move_calendar, 2},
     ann: [{1, 120}, {2, 120}, {3, 120}, {4, 120}], ben: [{1, 120}, {2, 120}, {3, 120}]},
    {{:shift, 1, :all, 60},
     ann: [{1, 180}, {2, 180}, {3, 180}, {4, 180}], ben: [{1, 180}, {2, 180}, {3, 180}]},
    {{:shift, 3, :following, 60},
     ann: [{1, 180}, {2, 180}, {3, 240}, {4, 240}], ben: [{1, 180}, {2, 180}, {3, 240}]},
    {{:move_calendar, 4},
     ann: [{1, 180}, {2, 180}, {3, 240}, {4, 240}], ben: [{1, 180}, {2, 180}, {3, 240}]},
    {{:delete, 2, :series}, ann: [{3, 240}, {4, 240}], ben: [{3, 240}]},
    {{:delete, 4, :series}, []}
  ]

  setup do
    with_scoped_config(:tymeslot,
      email_service_module: Tymeslot.Emails.EmailService,
      calendar_module: Operations,
      google_calendar_api_module: Google.CalendarAPI,
      outlook_calendar_api_module: Outlook.CalendarAPI,
      # The guests are changed more often than an account may email them.
      sending_budget: [
        new: [per_hour: 100, per_day: 100, per_recipient_hour: 100, per_recipient_day: 100]
      ]
    )

    user = insert(:user)
    insert(:profile, user: user, timezone: "Etc/UTC")

    # Addresses of the test's own: how often one is emailed is limited.
    guests = Map.new([:ann, :ben], &{&1, "#{&1}-#{user.id}@example.com"})
    first = Date.utc_today() |> Date.add(20) |> DateTime.new!(~T[09:30:00.000000])

    %{user: user, guests: guests, first: first}
  end

  for provider <- ["caldav", "google", "outlook"], journey <- [:event, :series] do
    test "the guests of a #{provider} #{journey} hold it as it is after every change", ctx do
      ctx = Map.merge(ctx, start(unquote(provider), ctx.user))

      steps = if unquote(journey) == :event, do: @event, else: @series

      Enum.reduce(steps, %{}, fn {change, expected}, calendars ->
        carry_out(change, ctx)
        calendars = GuestCalendars.import_emails(calendars, delivered())
        sync(ctx)

        held =
          for {name, address} <- ctx.guests,
              starts = GuestCalendars.starts(calendars, address),
              starts != [],
              do: {name, Enum.map(starts, &since(&1, ctx.first))}

        assert {change, Enum.sort(held)} == {change, expected}
        calendars
      end)
    end
  end

  defp since(start, first) do
    minutes = DateTime.diff(start, first, :minute)
    {div(minutes, 1440), rem(minutes, 1440)}
  end

  defp carry_out({:create, guests, rule}, ctx) do
    [integration | _other] = ctx.integrations

    assert {:ok, %{event: %{}}} =
             Changes.create_event(ctx.user.id, %{
               creating: %{
                 integration_id: integration.id,
                 calendar_id: integration.default_booking_calendar_id,
                 title: "Review",
                 attendees: Enum.map(guests, &ctx.guests[&1]),
                 recurrence_rule: rule
               },
               start_at: ctx.first,
               end_at: DateTime.add(ctx.first, 1, :hour),
               timezone: "Etc/UTC"
             })
  end

  defp carry_out({:guests, day, scope, guests}, ctx) do
    event = on_day(ctx, day)
    update(ctx, event, %{attendees: Enum.map(guests, &%{"email" => ctx.guests[&1]})}, scope)
  end

  defp carry_out({:shift, day, scope, minutes}, ctx) do
    event = on_day(ctx, day)

    changes = %{
      start_at: DateTime.add(event.start_at, minutes, :minute),
      end_at: DateTime.add(event.end_at, minutes, :minute)
    }

    updated = update(ctx, event, changes, scope)
    tell(ctx, event, updated, scope)
  end

  defp carry_out({:repeat, day, rule}, ctx),
    do: update(ctx, on_day(ctx, day), %{recurrence_rule: rule}, nil)

  # Only in the calendar's own app can a series be made a single event again.
  defp carry_out(:stop_repeating, ctx), do: ctx.stop_repeating.()

  defp carry_out({:move_calendar, day}, ctx) do
    event = on_day(ctx, day)

    [destination] =
      Enum.reject(ctx.integrations, &(&1.id == event.calendar_integration_id))

    assert {:ok, moved} =
             Changes.move_event(ctx.user.id, event, %{
               integration: reload(destination),
               calendar_id: destination.default_booking_calendar_id
             })

    refute moved[:source]
  end

  defp carry_out({:delete, day, scope}, ctx) do
    event = on_day(ctx, day)

    assert {:ok, %{attendees_notified: _notified}} =
             Changes.delete_event(ctx.user.id, event, scope, notify_attendees: true)
  end

  defp update(ctx, event, changes, scope) do
    assert {:ok, updated} =
             Changes.update_event(ctx.user.id, event, changes,
               recurrence_scope: scope || :this_only,
               timezone: "Etc/UTC"
             )

    AttendeeNotifications.membership_changed(event, updated, ctx.user.id)
    updated
  end

  defp tell(ctx, event, updated, scope) do
    integrations = CalendarGrid.list_active_integrations(ctx.user.id)
    assert {:ok, :sent} = Changes.tell_guests(ctx.user.id, integrations, event, updated, scope)
  end

  defp on_day(ctx, day) do
    date = ctx.first |> DateTime.to_date() |> Date.add(day)
    ids = Enum.map(ctx.integrations, & &1.id)

    rows =
      from(e in ProviderCalendarEventSchema, where: e.calendar_integration_id in ^ids)
      |> Repo.all()
      |> Enum.filter(&(DateTime.to_date(&1.start_at) == date))

    assert [_one] = Enum.map(rows, &{&1.uid, &1.provider_event_id, &1.calendar_integration_id})
    hd(rows)
  end

  # Every email the change sends, at once.
  defp delivered do
    for worker <- [MembershipWorker, Worker], job <- all_enqueued(worker: worker) do
      assert :ok = perform_job(worker, job.args)
    end

    for job <- Enum.sort_by(all_enqueued(worker: EmailWorker), & &1.id),
        do: assert(:ok = perform_job(EmailWorker, job.args))

    Repo.delete_all(Oban.Job)
    received_emails()
  end

  defp received_emails do
    receive do
      {:email, email} -> [email | received_emails()]
    after
      0 -> []
    end
  end

  defp sync(ctx) do
    for integration <- ctx.integrations, do: ctx.sync.(reload(integration))
    Repo.delete_all(Oban.Job)
  end

  defp reload(integration) do
    {:ok, integration} = CalendarIntegrationQueries.get(integration.id)
    integration
  end

  # Two calendars on one server, which lists `@` in an href as `%40`.
  defp start("caldav", user) do
    paths = ["/calendars/host/work/", "/calendars/host/projects/"]
    # A calendar left with little of what it held is taken for a failed read.
    server = CalDAVServer.start(Map.new(paths, &{&1 <> "others.ics", other_events()}))

    stub(HTTPClientMock, :request, fn method, url, body, _headers, _opts ->
      resources =
        server
        |> CalDAVServer.by_collection()
        |> Map.new(fn {path, resources} ->
          {path, Enum.map(resources, &put_elem(&1, 0, String.replace(elem(&1, 0), "@", "%40")))}
        end)

      CalDAVAccountStub.answer(%{calendars: paths, resources: resources}, method, url, body)
    end)

    integrations =
      for path <- paths do
        insert(:calendar_integration,
          user: user,
          provider: "caldav",
          base_url: "https://caldav.example.com",
          calendar_paths: [path],
          caldav_sync_tier: 3,
          default_booking_calendar_id: path,
          calendar_list: [%{id: path, path: path, name: path, selected: true, primary: true}]
        )
      end

    %{
      integrations: integrations,
      stop_repeating: fn ->
        for href <- CalDAVServer.hrefs(server), Path.basename(href) != "others.ics" do
          document = CalDAVServer.document(server, href)
          CalDAVServer.store(server, href, String.replace(document, ~r/RRULE:[^\r]*\r\n/, ""))
        end
      end,
      sync: fn integration -> assert {:ok, _reads} = CalDAVSync.run(integration, true) end
    }
  end

  defp start("google", user) do
    accounts = %{"work-token" => "work@example.com", "projects-token" => "projects@example.com"}
    google = RecurringGoogle.start(accounts)

    %{
      integrations:
        connected(accounts, user, "google", "https://www.googleapis.com/auth/calendar"),
      stop_repeating: fn -> RecurringGoogle.stop_repeating(google) end,
      sync: fn integration ->
        assert :ok = Google.SyncCycle.run(%{integration | google_sync_token: nil})
      end
    }
  end

  defp start("outlook", user) do
    accounts = %{"work-token" => "AAMk-work", "projects-token" => "AAMk-projects"}
    graph = RecurringOutlook.start(accounts)
    scope = "https://graph.microsoft.com/Calendars.ReadWrite offline_access"

    %{
      integrations: connected(accounts, user, "outlook", scope),
      stop_repeating: fn -> RecurringOutlook.stop_repeating(graph) end,
      sync: fn integration -> assert :ok = Outlook.SyncCycle.run(integration) end
    }
  end

  defp other_events do
    start = Date.utc_today() |> Date.add(60) |> Calendar.strftime("%Y%m%dT120000Z")

    Enum.join(
      [
        "BEGIN:VCALENDAR",
        "VERSION:2.0",
        "BEGIN:VEVENT",
        "UID:others",
        "DTSTAMP:20260101T090000Z",
        "DTSTART:#{start}",
        "DURATION:PT1H",
        "RRULE:FREQ=DAILY;COUNT=20",
        "SUMMARY:Lunch",
        "END:VEVENT",
        "END:VCALENDAR",
        ""
      ],
      "\r\n"
    )
  end

  # An integration for the one calendar of each account.
  defp connected(accounts, user, provider, scope) do
    for {token, calendar} <- accounts do
      insert(:calendar_integration,
        user: user,
        provider: provider,
        provider_account_email: "#{provider}-#{token}@example.com",
        oauth_scope: scope,
        access_token_encrypted: Encryption.encrypt(token),
        refresh_token_encrypted: Encryption.encrypt("refresh-token"),
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
        default_booking_calendar_id: calendar,
        calendar_list: [%{id: calendar, name: "Calendar", primary: true, selected: true}]
      )
    end
  end
end
