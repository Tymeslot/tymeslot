defmodule Tymeslot.Bookings.CaldavMovedEventTest do
  @moduledoc """
  A booking whose CalDAV event the host has moved to another of their
  calendars, changed before any sync has heard of the move. The change reaches
  the event where it is now, and no second one is written.

  The server is simulated over the HTTP client: `CalDAVServer` keeps the
  events, and `CalDAVAccountStub` answers the search for one from them.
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
  alias Tymeslot.Bookings.RescheduleRequest
  alias Tymeslot.CalDAVServer
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Calendar.CalDAV.OfflineQueue
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.Providers.CaldavCommon
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Integrations.Calendar.Shared.CancellationCheck
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Test.CalDAVAccountStub
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.SyncCalDavCalendarWorker

  setup :verify_on_exit!

  @work "/calendars/host/work/"
  @projects "/calendars/host/projects/"
  @grace "/calendars/grace/personal/"
  # Made since the account's calendars were last discovered.
  @new "/calendars/host/new/"

  setup do
    TestMocks.setup_email_mocks()
    with_scoped_config(:tymeslot, :calendar_module, Operations)
    server = CalDAVServer.start(%{})
    serve(server)

    %{user: user} = create_always_bookable_profile()

    # Only the booking calendar is selected, so no sync reads the others.
    integration =
      insert(:calendar_integration,
        user: user,
        provider: "caldav",
        base_url: "https://caldav.example.com",
        calendar_paths: [@work],
        default_booking_calendar_id: @work,
        calendar_list: [
          %{id: @work, path: @work, name: "Work", selected: true, primary: true},
          %{id: @projects, path: @projects, name: "Projects", selected: false},
          %{id: @grace, path: @grace, name: "Personal", selected: false, owner_name: "Grace"}
        ]
      )

    meeting =
      insert_meeting_for_user(user, %{
        calendar_integration_id: integration.id,
        calendar_path: @work
      })

    assert :ok = run(meeting, "create")
    assert [href] = CalDAVServer.hrefs(server)

    %{server: server, meeting: Repo.reload!(meeting), href: href}
  end

  describe "a booking given a new time" do
    test "has its event changed in the calendar it was moved to", ctx do
      # As the host's own client leaves it: under a name of its own, with a
      # property Tymeslot knows nothing of.
      CalDAVServer.move(ctx.server, ctx.href, @projects <> "moved.ics")
      edit(ctx.server, @projects <> "moved.ics", "CATEGORIES:Clients")
      meeting = reschedule(ctx.meeting)

      assert :ok = run(meeting, "update")

      assert [@projects <> "moved.ics"] = CalDAVServer.hrefs(ctx.server)
      document = CalDAVServer.document(ctx.server, @projects <> "moved.ics")
      assert starts_at?(document, meeting.start_time)
      assert document =~ "CATEGORIES:Clients"

      meeting = Repo.reload!(meeting)
      assert meeting.calendar_path == @projects
      # An event of this kind is addressed by the booking's own UID.
      assert meeting.provider_event_id == nil
    end

    test "has its event changed under the name another client gave it", ctx do
      CalDAVServer.move(ctx.server, ctx.href, @work <> "renamed.ics")
      meeting = reschedule(ctx.meeting)

      assert :ok = run(meeting, "update")

      assert [@work <> "renamed.ics"] = CalDAVServer.hrefs(ctx.server)

      assert ctx.server
             |> CalDAVServer.document(@work <> "renamed.ics")
             |> starts_at?(meeting.start_time)
    end

    test "has its event written anew when the host deleted it", ctx do
      CalDAVServer.remove(ctx.server, ctx.href)
      meeting = reschedule(ctx.meeting)

      assert :ok = run(meeting, "update")

      assert [ctx.href] == CalDAVServer.hrefs(ctx.server)
      assert ctx.server |> CalDAVServer.document(ctx.href) |> starts_at?(meeting.start_time)
    end

    test "is tried again, and has no second event, when a calendar gives no answer", ctx do
      CalDAVServer.move(ctx.server, ctx.href, @projects <> "moved.ics")
      meeting = reschedule(ctx.meeting)
      serve(ctx.server, failing: %{@projects => 503})

      refute run(meeting, "update") == :ok
      assert [@projects <> "moved.ics"] = CalDAVServer.hrefs(ctx.server)

      serve(ctx.server)
      assert :ok = run(meeting, "update")
      assert [@projects <> "moved.ics"] = CalDAVServer.hrefs(ctx.server)
    end

    test "has its event changed where it is by the sync that follows an outage", ctx do
      CalDAVServer.move(ctx.server, ctx.href, @projects <> "moved.ics")
      meeting = reschedule(ctx.meeting)
      serve(ctx.server, failing: %{@projects => 503})
      refute run(meeting, "update") == :ok

      replay_queue(meeting)
      assert [@projects <> "moved.ics"] = CalDAVServer.hrefs(ctx.server)

      serve(ctx.server)
      replay_queue(meeting)

      assert [@projects <> "moved.ics"] = CalDAVServer.hrefs(ctx.server)
      document = CalDAVServer.document(ctx.server, @projects <> "moved.ics")
      assert starts_at?(document, meeting.start_time)
    end

    # Once a sync has read the event, its cached copy holds an ETag, which a
    # moved event's old address refuses as it refuses that of a changed one.
    test "has its one event changed by the sync that follows, when an earlier sync had read it",
         ctx do
      store_other_event(ctx.server, DateTime.add(ctx.meeting.start_time, 1, :day))
      assert :ok = sync(ctx.meeting)
      CalDAVServer.move(ctx.server, ctx.href, @projects <> "moved.ics")
      meeting = reschedule(ctx.meeting)
      serve(ctx.server, failing: %{@projects => 503})
      refute run(meeting, "update") == :ok

      serve(ctx.server)
      assert :ok = sync(meeting)

      assert [@projects <> "moved.ics", @work <> "dentist.ics"] == CalDAVServer.hrefs(ctx.server)
      document = CalDAVServer.document(ctx.server, @projects <> "moved.ics")
      assert starts_at?(document, meeting.start_time)
    end

    test "has no second event when a calendar refuses to say, and its host is told", ctx do
      CalDAVServer.move(ctx.server, ctx.href, @projects <> "moved.ics")
      meeting = reschedule(ctx.meeting)
      serve(ctx.server, failing: %{@projects => 403})

      refute perform_job(
               CalendarEventWorker,
               %{"meeting_id" => meeting.id, "action" => "update"},
               attempt: 5
             ) == :ok

      assert_enqueued(worker: EmailWorker, args: %{"meeting_id" => meeting.id})

      replay_queue(meeting)
      assert [@projects <> "moved.ics"] = CalDAVServer.hrefs(ctx.server)
    end

    test "has its event written anew on a server that never lists its calendars", ctx do
      CalDAVServer.remove(ctx.server, ctx.href)
      serve(ctx.server, failing: %{discovery: 403})

      assert :ok = ctx.meeting |> reschedule() |> run("update")
      assert [ctx.href] == CalDAVServer.hrefs(ctx.server)
    end

    test "leaves an event found only in a calendar not listed yet, and asks the host", ctx do
      CalDAVServer.move(ctx.server, ctx.href, @new <> "moved.ics")
      serve(ctx.server, unlisted: [@new])
      before = CalDAVServer.document(ctx.server, @new <> "moved.ics")

      ctx.meeting |> reschedule() |> run("update")

      assert [@new <> "moved.ics"] = CalDAVServer.hrefs(ctx.server)
      assert CalDAVServer.document(ctx.server, @new <> "moved.ics") == before
      assert_enqueued(worker: EmailWorker, args: %{"meeting_id" => ctx.meeting.id})
    end

    # It may be Grace's own copy, imported from an invitation.
    test "leaves an event found only in a colleague's calendar, and asks the host", ctx do
      CalDAVServer.move(ctx.server, ctx.href, @grace <> "copy.ics")
      before = CalDAVServer.document(ctx.server, @grace <> "copy.ics")

      ctx.meeting |> reschedule() |> run("update")

      assert [@grace <> "copy.ics"] = CalDAVServer.hrefs(ctx.server)
      assert CalDAVServer.document(ctx.server, @grace <> "copy.ics") == before
      assert Repo.reload!(ctx.meeting).calendar_path == @work
      assert_enqueued(worker: EmailWorker, args: %{"meeting_id" => ctx.meeting.id})
    end
  end

  # The request deletes the event, and the new time writes it again under the
  # same name, here by the sync that follows an outage.
  describe "a booking given a new time during an outage, after its host asked for one" do
    setup ctx do
      assert :ok = RescheduleRequest.send_reschedule_request(ctx.meeting)
      assert :ok = run(ctx.meeting, "delete")
      assert CalDAVServer.hrefs(ctx.server) == []

      ctx.meeting
      |> Repo.reload!()
      |> Changeset.change(reschedule_requested_at: nil)
      |> Repo.update!()
      |> reschedule()

      CalDAVServer.script(ctx.server, :put, List.duplicate({:lost, 503}, 5))
      refute run(ctx.meeting, "update") == :ok
      assert CalDAVServer.hrefs(ctx.server) == []

      CalDAVServer.script(ctx.server, :put, [])
      replay_queue(ctx.meeting)
      assert CalDAVServer.hrefs(ctx.server) == [ctx.href]
      :ok
    end

    test "is cancelled when its host then deletes the event", ctx do
      assert ctx.meeting |> Repo.reload!() |> CancellationCheck.cancellable?()
    end

    test "keeps to its one event when the host then moves it", ctx do
      CalDAVServer.move(ctx.server, ctx.href, @projects <> "moved.ics")

      ctx.meeting |> Repo.reload!() |> reschedule()
      assert :ok = run(ctx.meeting, "update")
      assert [@projects <> "moved.ics"] = CalDAVServer.hrefs(ctx.server)
    end
  end

  describe "a booking cancelled" do
    setup ctx do
      ctx.meeting |> Changeset.change(status: :cancelled) |> Repo.update!()
      :ok
    end

    test "has its event deleted from the calendar it was moved to", ctx do
      CalDAVServer.move(ctx.server, ctx.href, @projects <> "moved.ics")

      assert :ok = run(ctx.meeting, "delete")
      assert CalDAVServer.hrefs(ctx.server) == []
    end

    test "leaves a colleague's copy of an event its host deleted", ctx do
      CalDAVServer.move(ctx.server, ctx.href, @grace <> "copy.ics")

      run(ctx.meeting, "delete")
      assert [@grace <> "copy.ics"] = CalDAVServer.hrefs(ctx.server)
      refute CalendarEventMapping.deleted?(Repo.reload!(ctx.meeting))
      assert_host_told(ctx.meeting)
    end

    test "has its event deleted from a calendar of the host's own not listed yet", ctx do
      CalDAVServer.move(ctx.server, ctx.href, @new <> "moved.ics")
      serve(ctx.server, unlisted: [@new])

      assert :ok = run(ctx.meeting, "delete")
      assert CalDAVServer.hrefs(ctx.server) == []
      assert CalendarEventMapping.deleted?(Repo.reload!(ctx.meeting))
      refute_enqueued(worker: EmailWorker)
    end

    # Nextcloud and sabre/dav list one that somebody shares with the account among
    # its own.
    for {whose, account} <- [
          {"a colleague's", [owners: %{@new => "/principals/grace/"}]},
          {"shared with the host", [shared: [@new]]},
          {"nobody's known", [owners: %{@new => nil}]},
          {"one the server will not say the owner of", [failing: %{{:owner, @new} => 403}]}
        ] do
      test "leaves an event in a calendar not listed that is #{whose}, and tells the host", ctx do
        CalDAVServer.move(ctx.server, ctx.href, @new <> "copy.ics")
        serve(ctx.server, [unlisted: [@new]] ++ unquote(Macro.escape(account)))

        run(ctx.meeting, "delete")
        assert [@new <> "copy.ics"] = CalDAVServer.hrefs(ctx.server)
        refute CalendarEventMapping.deleted?(Repo.reload!(ctx.meeting))
        assert_host_told(ctx.meeting)
      end
    end

    test "leaves an event in a listed calendar that somebody shares with the host", ctx do
      CalDAVServer.move(ctx.server, ctx.href, @projects <> "copy.ics")
      serve(ctx.server, owners: %{@projects => "/principals/grace/"})

      run(ctx.meeting, "delete")
      assert [@projects <> "copy.ics"] = CalDAVServer.hrefs(ctx.server)
      assert_host_told(ctx.meeting)
    end

    test "is tried again while the server does not say whose the calendar is", ctx do
      CalDAVServer.move(ctx.server, ctx.href, @new <> "moved.ics")
      serve(ctx.server, unlisted: [@new], failing: %{{:owner, @new} => 503})
      refute run(ctx.meeting, "delete") == :ok
      assert [@new <> "moved.ics"] = CalDAVServer.hrefs(ctx.server)
      refute_enqueued(worker: EmailWorker)

      serve(ctx.server, unlisted: [@new])
      assert :ok = run(ctx.meeting, "delete")
      assert CalDAVServer.hrefs(ctx.server) == []
    end

    # Nobody is to be told that an event already gone could not be deleted.
    test "is done with when its event is gone, though a calendar refuses to say", ctx do
      CalDAVServer.remove(ctx.server, ctx.href)
      serve(ctx.server, failing: %{@projects => 403})

      assert :ok = run(ctx.meeting, "delete")
      refute CalendarEventMapping.deleted?(Repo.reload!(ctx.meeting))
      refute_enqueued(worker: EmailWorker)
    end

    test "is tried again when a calendar gives no answer", ctx do
      CalDAVServer.move(ctx.server, ctx.href, @projects <> "moved.ics")
      serve(ctx.server, failing: %{@projects => 503})
      refute run(ctx.meeting, "delete") == :ok

      serve(ctx.server)
      assert :ok = run(ctx.meeting, "delete")
      assert CalDAVServer.hrefs(ctx.server) == []
    end
  end

  # Answers the searches from what the server holds at the time. `unlisted` are
  # calendars the server has and the integration does not list; the rest goes to
  # the account (`CalDAVAccountStub`).
  defp serve(server, account \\ []) do
    {unlisted, account} = Keyword.pop(account, :unlisted, [])

    stub(HTTPClientMock, :request, fn method, url, body, _headers, _opts ->
      account
      |> Map.new()
      |> Map.merge(%{
        calendars: [@work, @projects, @grace] ++ unlisted,
        resources: CalDAVServer.by_collection(server)
      })
      |> CalDAVAccountStub.answer(method, url, body)
    end)
  end

  defp assert_host_told(meeting) do
    assert_enqueued(
      worker: EmailWorker,
      args: %{
        "meeting_id" => meeting.id,
        "change" => "delete",
        "error_reason" => "event_calendar_not_ours"
      }
    )
  end

  # The start of every sync.
  defp replay_queue(meeting) do
    {:ok, integration} = CalendarIntegrationQueries.get(meeting.calendar_integration_id)
    OfflineQueue.flush(integration, CaldavCommon.client_for_integration(integration))
  end

  # A calendar that lists nothing at all is taken for a failed read, so the
  # host has something else in it.
  defp store_other_event(server, start_time) do
    CalDAVServer.store(
      server,
      @work <> "dentist.ics",
      Enum.join(
        [
          "BEGIN:VCALENDAR",
          "VERSION:2.0",
          "BEGIN:VEVENT",
          "UID:dentist",
          "DTSTAMP:20260101T090000Z",
          "DTSTART:#{Calendar.strftime(start_time, "%Y%m%dT%H%M%SZ")}",
          "DURATION:PT30M",
          "SUMMARY:Dentist",
          "END:VEVENT",
          "END:VCALENDAR",
          ""
        ],
        "\r\n"
      )
    )
  end

  defp sync(meeting) do
    perform_job(SyncCalDavCalendarWorker, %{
      "calendar_integration_id" => meeting.calendar_integration_id,
      "force_full_fetch" => true
    })
  end

  defp edit(server, href, line) do
    document = CalDAVServer.document(server, href)

    CalDAVServer.store(
      server,
      href,
      String.replace(document, "END:VEVENT", line <> "\r\nEND:VEVENT")
    )
  end

  defp starts_at?(document, start_time),
    do: document =~ ~r/DTSTART[^\r\n]*:#{Calendar.strftime(start_time, "%Y%m%dT%H%M%S")}/

  defp reschedule(meeting) do
    meeting
    |> Changeset.change(
      start_time: DateTime.add(meeting.start_time, 3600, :second),
      end_time: DateTime.add(meeting.end_time, 3600, :second)
    )
    |> Repo.update!()
  end

  defp run(meeting, action),
    do: perform_job(CalendarEventWorker, %{"meeting_id" => meeting.id, "action" => action})
end
