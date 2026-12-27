defmodule Tymeslot.Bookings.HostMoveDuringOutageTest do
  @moduledoc """
  A change to a booking waits for a calendar that does not take it at the
  moment, and the host moves the event there meanwhile. Their move is neither
  undone without a word nor lost sight of, whatever the calendar's provider.

  Each provider is simulated over the HTTP client, with its real client and the
  calendar runtime in front of it.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.MeetingTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.CalDAVServer
  alias Tymeslot.ExchangeMailbox
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Calendar.CalDAV.OfflineQueue
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.Providers.CaldavCommon
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.CalDAVAccountStub
  alias Tymeslot.Test.FakeGoogleCalendar
  alias Tymeslot.Test.FakeOutlookGraph
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker

  @work "/calendars/host/work/"

  setup :verify_on_exit!

  for provider <- ~w(google outlook exchange caldav) do
    describe "on #{provider}" do
      setup do
        booked(unquote(provider))
      end

      test "the host's time stands when the booking has not moved, and is flagged", ctx do
        moved_to = hours_after(ctx.meeting, 5)
        host_moves(ctx.calendar, ctx.meeting, moved_to)
        ctx.meeting |> Changeset.change(location: "Room 7") |> Repo.update!()

        assert :ok = run(ctx.meeting, "update", waited: 1)

        assert starts_at(ctx.calendar) == elem(moved_to, 0)
        assert content(ctx.calendar) =~ "Room 7"

        meeting = Repo.reload!(ctx.meeting)
        assert meeting.start_time == ctx.meeting.start_time
        assert meeting.calendar_sync_status == :externally_modified
        assert [%{"discrepancy" => "modified"}] = notices(meeting)
      end

      test "the booking's new time wins when it moved too, and the host is told", ctx do
        host_moves(ctx.calendar, ctx.meeting, hours_after(ctx.meeting, 5))
        meeting = reschedule(ctx.meeting, 24)

        assert :ok = run(meeting, "update", waited: 1)

        assert starts_at(ctx.calendar) == meeting.start_time
        assert Repo.reload!(meeting).calendar_sync_status == nil
        assert [%{"discrepancy" => "modified"}] = notices(meeting)
      end

      test "a new time alone is written, whichever it is, and nobody is told", ctx do
        for hours <- [24, 24, -48], reduce: ctx.meeting do
          meeting ->
            meeting = reschedule(meeting, hours)
            assert :ok = run(meeting, "update", waited: 1)
            assert starts_at(ctx.calendar) == meeting.start_time
            Repo.reload!(meeting)
        end

        assert notices(ctx.meeting) == []
      end

      test "a meeting made longer by the host only is followed", ctx do
        {start_time, end_time} = hours_after(ctx.meeting, 0)
        longer = DateTime.add(end_time, 15, :minute)
        host_moves(ctx.calendar, ctx.meeting, {start_time, longer})

        assert :ok = run(ctx.meeting, "update", waited: 1)

        assert Repo.reload!(ctx.meeting).end_time == longer
        assert notices(ctx.meeting) == []
      end
    end
  end

  describe "a change that waited" do
    test "waits on while the event cannot be read, and leaves it as it is" do
      ctx = booked("google")
      moved_to = hours_after(ctx.meeting, 5)
      host_moves(ctx.calendar, ctx.meeting, moved_to)
      FakeGoogleCalendar.fail_lookups(ctx.calendar.server, ctx.calendar.path, 503)

      assert {:snooze, _seconds} = run(ctx.meeting, "update", waited: 1)
      assert starts_at(ctx.calendar) == elem(moved_to, 0)
      assert Repo.reload!(ctx.meeting).calendar_sync_status == nil
    end

    test "keeps the time of an event the host moved to another calendar as well" do
      ctx = booked("google")
      {_path, other} = FakeGoogleCalendar.calendars()
      moved_to = hours_after(ctx.meeting, 5)
      host_moves(ctx.calendar, ctx.meeting, moved_to)
      FakeGoogleCalendar.move(ctx.calendar.server, ctx.meeting.provider_event_id)

      assert :ok = run(ctx.meeting, "update", waited: 1)

      assert starts_at(ctx.calendar) == elem(moved_to, 0)

      assert %{calendar_path: ^other, calendar_sync_status: :externally_modified} =
               Repo.reload!(ctx.meeting)
    end

    # What takes a Teams meeting off a booking that has moved to another place.
    test "replaces an event where the host has moved it" do
      ctx = booked("outlook")
      moved_to = hours_after(ctx.meeting, 5)
      host_moves(ctx.calendar, ctx.meeting, moved_to)

      assert :ok =
               perform_job(
                 CalendarEventWorker,
                 %{
                   "action" => "replace",
                   "meeting_id" => ctx.meeting.id,
                   "event_id" => ctx.meeting.provider_event_id
                 },
                 meta: %{"snoozed" => 1}
               )

      assert starts_at(ctx.calendar) == elem(moved_to, 0)

      meeting = Repo.reload!(ctx.meeting)
      refute meeting.provider_event_id == ctx.meeting.provider_event_id
      assert meeting.calendar_sync_status == :externally_modified
    end
  end

  # As the worker's own runs go: the first meets the outage, the next lands.
  # A CalDAV change is queued for the next sync besides, which replays it before
  # it reads the calendar.
  describe "a CalDAV change replayed by the sync" do
    setup do
      booked("caldav")
    end

    test "leaves the event where the host moved it, and flags it", ctx do
      ctx.meeting |> Changeset.change(location: "Room 7") |> Repo.update!()
      queue_by_outage(ctx.calendar, ctx.meeting)
      moved_to = hours_after(ctx.meeting, 5)
      host_moves(ctx.calendar, ctx.meeting, moved_to)

      replay(ctx.calendar)

      assert starts_at(ctx.calendar) == elem(moved_to, 0)
      assert content(ctx.calendar) =~ "Room 7"
      assert Repo.reload!(ctx.meeting).calendar_sync_status == :externally_modified

      # The job still waiting finds the same.
      assert :ok = run(ctx.meeting, "update", waited: 1)
      assert starts_at(ctx.calendar) == elem(moved_to, 0)
      assert [_told_once] = notices(ctx.meeting)
    end

    test "writes the booking's new time over it, and tells the host", ctx do
      meeting = reschedule(ctx.meeting, 24)
      queue_by_outage(ctx.calendar, meeting)
      host_moves(ctx.calendar, meeting, hours_after(ctx.meeting, 5))

      replay(ctx.calendar)

      assert starts_at(ctx.calendar) == meeting.start_time

      assert :ok = run(meeting, "update", waited: 1)
      assert [_told_once] = notices(meeting)
      assert Repo.reload!(meeting).calendar_sync_status == nil
    end

    test "is written as it is when the host left the event alone", ctx do
      meeting = reschedule(ctx.meeting, 24)
      queue_by_outage(ctx.calendar, meeting)

      replay(ctx.calendar)

      assert starts_at(ctx.calendar) == meeting.start_time
      assert notices(meeting) == []
    end

    defp queue_by_outage(calendar, meeting) do
      CalDAVServer.script(calendar.server, :put, List.duplicate({:lost, 503}, 10))
      assert {:snooze, _seconds} = run(meeting, "update")
      CalDAVServer.script(calendar.server, :put, [])
    end

    # The start of every sync.
    defp replay(%{integration: integration}) do
      {:ok, integration} = CalendarIntegrationQueries.get(integration.id)
      OfflineQueue.flush(integration, CaldavCommon.client_for_integration(integration))
    end
  end

  # ---------------------------------------------------------------------------
  # The calendars
  # ---------------------------------------------------------------------------

  defp booked(provider) do
    TestMocks.setup_email_mocks()
    %{user: user} = create_always_bookable_profile()
    calendar = start(provider, user)

    meeting =
      insert_meeting_for_user(user, %{
        calendar_integration_id: calendar.integration.id,
        calendar_path: calendar.path
      })

    assert :ok = run(meeting, "create")
    %{calendar: calendar, meeting: Repo.reload!(meeting)}
  end

  defp start("google", user) do
    google = FakeGoogleCalendar.start()
    {path, _other} = FakeGoogleCalendar.calendars()

    %{
      provider: :google,
      server: google,
      path: path,
      integration: FakeGoogleCalendar.integration(user)
    }
  end

  defp start("outlook", user) do
    graph = FakeOutlookGraph.start()
    {path, _other} = FakeOutlookGraph.calendars()

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "outlook",
        provider_account_email: "host@example.com",
        oauth_scope: "https://graph.microsoft.com/Calendars.ReadWrite offline_access",
        access_token_encrypted: Encryption.encrypt("graph-access-token"),
        refresh_token_encrypted: Encryption.encrypt("graph-refresh-token"),
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
        default_booking_calendar_id: path,
        calendar_list: [
          %{"id" => path, "name" => "Calendar", "primary" => true, "selected" => true}
        ]
      )

    %{provider: :outlook, server: graph, path: path, integration: integration}
  end

  defp start("exchange", user) do
    with_scoped_config(:tymeslot,
      http_client_module: Tymeslot.Infrastructure.HTTPClient,
      calendar_module: Operations
    )

    mailbox = ExchangeMailbox.start()

    %{
      provider: :exchange,
      server: mailbox,
      path: "main-folder",
      integration: ExchangeMailbox.integration(user)
    }
  end

  defp start("caldav", user) do
    with_scoped_config(:tymeslot, :calendar_module, Operations)
    server = CalDAVServer.start(%{})

    stub(HTTPClientMock, :request, fn method, url, body, _headers, _opts ->
      CalDAVAccountStub.answer(
        %{calendars: [@work], resources: CalDAVServer.by_collection(server)},
        method,
        url,
        body
      )
    end)

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "caldav",
        base_url: "https://caldav.example.com",
        calendar_paths: [@work],
        default_booking_calendar_id: @work,
        calendar_list: [%{id: @work, path: @work, name: "Work", selected: true, primary: true}]
      )

    %{provider: :caldav, server: server, path: @work, integration: integration}
  end

  defp host_moves(%{provider: :google} = calendar, meeting, {start_time, end_time}) do
    FakeGoogleCalendar.change(calendar.server, calendar.path, meeting.provider_event_id, %{
      "start" => %{"dateTime" => DateTime.to_iso8601(start_time)},
      "end" => %{"dateTime" => DateTime.to_iso8601(end_time)}
    })
  end

  defp host_moves(%{provider: :outlook} = calendar, meeting, {start_time, end_time}) do
    graph_time =
      &%{
        "dateTime" => &1 |> DateTime.to_naive() |> NaiveDateTime.to_iso8601(),
        "timeZone" => "UTC"
      }

    calendar.server
    |> FakeOutlookGraph.event(meeting.provider_event_id)
    |> Map.merge(%{"start" => graph_time.(start_time), "end" => graph_time.(end_time)})
    |> then(&FakeOutlookGraph.put(calendar.server, &1))
  end

  defp host_moves(%{provider: :exchange} = calendar, meeting, {start_time, end_time}) do
    ExchangeMailbox.change(calendar.server, meeting.provider_event_id, %{
      "Start" => DateTime.to_iso8601(start_time),
      "End" => DateTime.to_iso8601(end_time)
    })
  end

  defp host_moves(%{provider: :caldav} = calendar, _meeting, {start_time, end_time}) do
    [href] = CalDAVServer.hrefs(calendar.server)

    document =
      calendar.server
      |> CalDAVServer.document(href)
      |> String.replace(~r/DTSTART[^\r\n]*/, "DTSTART:" <> ical_time(start_time))
      |> String.replace(~r/DTEND[^\r\n]*/, "DTEND:" <> ical_time(end_time))

    CalDAVServer.store(calendar.server, href, document)
  end

  defp starts_at(%{provider: :google} = calendar) do
    [{_calendar, event}] = FakeGoogleCalendar.live_events(calendar.server)
    {:ok, start, _offset} = DateTime.from_iso8601(event["start"]["dateTime"])
    DateTime.truncate(start, :second)
  end

  defp starts_at(%{provider: :outlook} = calendar) do
    [%{"start" => %{"dateTime" => start, "timeZone" => zone}}] =
      FakeOutlookGraph.live_events(calendar.server)

    start
    |> NaiveDateTime.from_iso8601!()
    |> DateTime.from_naive!(zone)
    |> DateTime.shift_zone!("Etc/UTC")
    |> DateTime.truncate(:second)
  end

  defp starts_at(%{provider: :exchange} = calendar) do
    [{_id, %{"Start" => start}}] = Map.to_list(ExchangeMailbox.items(calendar.server))
    {:ok, start, _offset} = DateTime.from_iso8601(start)
    start
  end

  defp starts_at(%{provider: :caldav} = calendar) do
    [_line | parts] =
      Regex.run(
        ~r/DTSTART[^\r\n:]*:(\d{4})(\d\d)(\d\d)T(\d\d)(\d\d)(\d\d)Z/,
        content(calendar)
      )

    [year, month, day, hour, minute, second] = Enum.map(parts, &String.to_integer/1)
    DateTime.new!(Date.new!(year, month, day), Time.new!(hour, minute, second))
  end

  defp content(%{provider: :google} = calendar),
    do: calendar.server |> FakeGoogleCalendar.live_events() |> inspect(limit: :infinity)

  defp content(%{provider: :outlook} = calendar),
    do: calendar.server |> FakeOutlookGraph.live_events() |> inspect(limit: :infinity)

  defp content(%{provider: :exchange} = calendar),
    do: calendar.server |> ExchangeMailbox.items() |> inspect(limit: :infinity)

  defp content(%{provider: :caldav} = calendar) do
    [href] = CalDAVServer.hrefs(calendar.server)
    CalDAVServer.document(calendar.server, href)
  end

  defp ical_time(time), do: Calendar.strftime(time, "%Y%m%dT%H%M%SZ")

  # ---------------------------------------------------------------------------

  defp hours_after(meeting, hours) do
    {DateTime.add(meeting.start_time, hours, :hour), DateTime.add(meeting.end_time, hours, :hour)}
  end

  defp reschedule(meeting, hours) do
    {start_time, end_time} = hours_after(meeting, hours)

    meeting
    |> Changeset.change(start_time: start_time, end_time: end_time)
    |> Repo.update!()
  end

  defp notices(meeting) do
    [
      worker: EmailWorker,
      args: %{"action" => "send_external_booking_change", "meeting_id" => meeting.id}
    ]
    |> all_enqueued()
    |> Enum.map(& &1.args)
  end

  defp run(meeting, action, opts \\ []) do
    perform_job(CalendarEventWorker, %{"meeting_id" => meeting.id, "action" => action},
      meta: %{"snoozed" => Keyword.get(opts, :waited, 0)}
    )
  end
end
