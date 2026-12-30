defmodule Tymeslot.Workers.CheckOutlookBookingWorkerTest do
  @moduledoc """
  What becomes of a booking whose Outlook event is reported gone, by a change
  notification or by a delta: cancelled when the event was deleted, kept and
  followed when it was moved to another calendar, which gives it a new id, and
  looked up again while Graph cannot say. Where it never says, the booking
  stands and its host is told, once, that the event is gone.

  Only the HTTP client is stubbed, with Graph as this account sees it: `serve/1`
  answers every read from the events each calendar holds.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :calendar
  @moduletag :integration

  import ExUnit.CaptureLog
  import Mox
  import Tymeslot.ConfigTestHelpers

  import Tymeslot.Test.OutlookCalendarFeeds,
    only: [calendar_list: 0, event: 5, outlook: 0, page: 2, reload: 1]

  alias Ecto.Changeset
  alias Tymeslot.Bookings.CalendarJobs
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPI, as: OutlookCalendarAPI
  alias Tymeslot.Integrations.Calendar.Outlook.DeltaSync
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Integrations.HealthCheck.IntegrationHealthStateSchema
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.CheckOutlookBookingWorker
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.RefreshOutlookCalendarWorker
  alias Tymeslot.Workers.SyncOutlookCalendarWorker

  @uid "ical-booking"
  @from "2030-06-04T11:00:00"
  @to "2030-06-04T12:00:00"

  setup :verify_on_exit!

  setup do
    stub_with(OutlookCalendarAPIMock, OutlookCalendarAPI)
    integration = outlook()
    %{integration: integration, meeting: booking(integration, "old", "own-default")}
  end

  for path <- [:notification, :delta] do
    describe "an event the #{path} reports gone" do
      @describetag path: path

      test "cancels the booking and tells the guest when it was deleted", ctx do
        serve(%{})
        report_gone(ctx)

        # Nothing is decided, and the row that names the UID kept, until the
        # event has been looked for.
        assert_kept(ctx.meeting, "old", "own-default")
        assert cached(ctx.integration) == {"own-default", "old"}

        assert :ok = check()

        assert_cancelled(ctx.meeting)
        assert cached(ctx.integration) == nil
      end

      test "keeps the booking and follows the event when it was moved", ctx do
        serve(%{"own-projects" => [booked("new")]})
        report_gone(ctx)
        assert :ok = check()

        assert_kept(ctx.meeting, "new", "own-projects")
        assert cached(ctx.integration) == nil
      end

      test "is looked up again while Graph is unwell, and then cancelled", ctx do
        serve(%{}, %{"/me/calendars/own-projects/events" => answer(503, "ServiceUnavailable")})
        report_gone(ctx)

        assert {:snooze, 120} = check()
        assert_kept(ctx.meeting, "old", "own-default")
        assert cached(ctx.integration) == {"own-default", "old"}
        assert sync_failures(ctx.integration) == 0

        serve(%{})
        assert :ok = check()
        assert_cancelled(ctx.meeting)
      end

      test "is looked up again while Graph is unwell, and then followed", ctx do
        serve(%{}, %{"/me/calendars" => answer(503, "ServiceUnavailable")})
        report_gone(ctx)
        assert {:snooze, 120} = check()

        serve(%{"own-projects" => [booked("new")]})
        assert :ok = check()
        assert_kept(ctx.meeting, "new", "own-projects")
      end

      test "keeps a booking moved to another time while its event was looked for", ctx do
        earlier = DateTime.add(ctx.meeting.start_time, -1, :hour)

        search = fn ->
          ctx.meeting |> Changeset.change(start_time: earlier) |> Repo.update!()
          ok(%{"value" => []})
        end

        serve(%{}, %{"/me/calendars/own-projects/events" => search})
        report_gone(ctx)
        assert :ok = check()

        assert_kept(ctx.meeting, "old", "own-default")
        assert Repo.reload!(ctx.meeting).start_time == earlier
      end

      test "keeps the booking and tells the host when Graph refuses the search", ctx do
        serve(%{}, %{"/me/calendars/own-projects/events" => answer(400, "ErrorInvalidRequest")})
        report_gone(ctx)
        assert :ok = check()

        assert_kept_and_host_told(ctx.meeting, "old", "own-default")
        assert cached(ctx.integration) == nil
      end

      test "keeps the booking and tells the host when its UID is not known", ctx do
        Repo.delete_all(ProviderCalendarEventSchema)
        serve(%{})
        report_gone(ctx)
        assert_kept(ctx.meeting, "old", "own-default")

        assert capture_log(fn -> assert :ok = check() end) =~ "its UID unknown"

        assert_kept_and_host_told(ctx.meeting, "old", "own-default")
      end

      test "follows the event by the UID the booking kept when no row has it", ctx do
        Repo.delete_all(ProviderCalendarEventSchema)
        ctx.meeting |> Changeset.change(provider_event_ical_uid: @uid) |> Repo.update!()
        serve(%{"own-projects" => [booked("new")]})
        report_gone(ctx)
        assert :ok = check()

        assert_kept(ctx.meeting, "new", "own-projects")
      end

      test "tells nobody when its UID is not known but its id still answers", ctx do
        Repo.delete_all(ProviderCalendarEventSchema)
        serve(%{})
        report_gone(ctx)

        serve(%{"own-default" => [booked("old")]})
        assert :ok = check()

        assert_kept(ctx.meeting, "old", "own-default")
      end
    end
  end

  describe "telling the host of an event Graph refuses to look for" do
    setup do
      serve(%{}, %{"/me/calendars/own-projects/events" => answer(400, "ErrorInvalidRequest")})
      serve_delta([removed("old")])
      :ok
    end

    test "happens once when a notification and a delta both report it", ctx do
      notify(ctx.integration, "old")
      assert :ok = DeltaSync.fetch_and_apply(ctx.integration)
      assert [:ok, :ok] = Enum.map(pending(), &perform/1)

      assert_kept_and_host_told(ctx.meeting, "old", "own-default")
    end

    test "happens once when a delta reports it days after the first check ended", ctx do
      notify(ctx.integration, "old")
      assert :ok = check()

      Repo.update_all(from(j in Oban.Job, where: j.worker == ^inspect(EmailWorker)),
        set: [inserted_at: hours_ago(80)]
      )

      assert :ok = DeltaSync.fetch_and_apply(ctx.integration)
      assert :ok = check()

      assert_kept_and_host_told(ctx.meeting, "old", "own-default")
    end

    test "is asked again when it cannot be queued, and tells the host once", ctx do
      notify(ctx.integration, "old")
      assert [job] = pending()

      JobRefusal.with_refused_inserts(JobRefusal.worker(EmailWorker), :refused, fn ->
        assert {:error, :refused} = perform_job(CheckOutlookBookingWorker, job.args)
      end)

      # The check, run again as its job is retried.
      assert :ok = perform_job(CheckOutlookBookingWorker, job.args)

      assert_kept_and_host_told(ctx.meeting, "old", "own-default")
    end
  end

  describe "a delta with a removal still to be checked" do
    test "stores its link and leaves the sync healthy", %{integration: integration} do
      serve(%{}, %{"/me/calendars" => answer(503, "ServiceUnavailable")})
      serve_delta([removed("old")])

      # The other calendars' feeds have nothing to read here.
      integration = only_default(integration)

      assert :ok =
               perform_job(RefreshOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id
               })

      assert reload(integration).graph_delta_link =~ "$deltatoken=next"
      assert_enqueued(worker: CheckOutlookBookingWorker, args: %{"event_id" => "old"})
      assert sync_failures(integration) == 0
    end

    test "is read again when the check could not be queued", %{
      integration: integration,
      meeting: meeting
    } do
      serve(%{})
      serve_delta([removed("old")])

      JobRefusal.with_refused_inserts(
        JobRefusal.worker(CheckOutlookBookingWorker),
        :refused,
        fn -> assert {:error, :hard} = DeltaSync.fetch_and_apply(integration) end
      )

      assert reload(integration).graph_delta_link =~ "$deltatoken=default"
      assert cached(integration) == {"own-default", "old"}
      assert_kept(meeting, "old", "own-default")
    end
  end

  # A 404 names what was not found only by the request it answers.
  describe "a 404 about something other than the event" do
    for {what, path} <- [
          {"the mailbox's calendars", "/me/calendars"},
          {"a calendar searched", "/me/calendars/own-projects/events"},
          {"a colleague's calendar", "/me/calendars/pat-cal/events"}
        ] do
      test "does not cancel the booking: #{what}", ctx do
        serve(%{}, %{unquote(path) => answer(404, "MailboxNotEnabledForRESTAPI")})
        notify(ctx.integration, "old")

        assert {:snooze, _seconds} = check()
        assert_kept(ctx.meeting, "old", "own-default")
      end
    end

    test "does not cancel the booking: the event found, gone again when read", ctx do
      serve(%{"own-projects" => [booked("new")]}, %{
        "/me/events/new" => answer(404, "ErrorItemNotFound"),
        "/me/calendars/own-projects/events/new" => answer(404, "ErrorItemNotFound")
      })

      notify(ctx.integration, "old")

      assert {:snooze, _seconds} = check()
      assert_kept(ctx.meeting, "old", "own-default")
    end

    # Its events may stand there still, out of the account's reach.
    test "does not cancel a booking in a calendar no longer shared with the account" do
      integration = outlook()
      meeting = booking(integration, "in-pats", "pat-cal", "ical-pats")

      serve(%{}, %{}, ["own-default", "own-projects"])
      assert :ok = feed_check(integration, "in-pats", "ical-pats")

      assert_kept_and_host_told(meeting, "in-pats", "pat-cal")
    end

    test "does not cancel the booking when the account can write to no calendar", ctx do
      serve(%{}, %{}, [])
      notify(ctx.integration, "old")

      assert {:snooze, _seconds} = check()
      assert_kept(ctx.meeting, "old", "own-default")
    end
  end

  # Graph was never asked, so nothing is known of the event.
  test "a token Microsoft would not renew is no answer: the lookup is made again", ctx do
    with_scoped_config(:tymeslot,
      outlook_oauth: [client_id: "client", client_secret: "secret", state_secret: "state"]
    )

    serve(%{})
    notify(ctx.integration, "old")

    ctx.integration
    |> Changeset.change(token_expires_at: DateTime.add(DateTime.utc_now(:second), -60))
    |> Repo.update!()

    stub(Tymeslot.HTTPClientMock, :request, fn :post, _url, _body, _headers, _opts ->
      {:ok, %Req.Response{status: 400, body: ~s({"error":"invalid_request"})}}
    end)

    capture_log(fn -> assert {:snooze, 120} = check() end)
    assert_kept(ctx.meeting, "old", "own-default")
    assert cached(ctx.integration) == {"own-default", "old"}
  end

  test "a lookup that crashes is made again, and nothing decided", ctx do
    serve(%{})
    notify(ctx.integration, "old")

    stub(OutlookCalendarAPIMock, :list_calendars, fn _integration -> raise "unreadable" end)

    capture_log(fn -> assert {:snooze, 120} = check() end)
    assert_kept(ctx.meeting, "old", "own-default")
    assert cached(ctx.integration) == {"own-default", "old"}
  end

  describe "a lookup that only ever fails for the moment" do
    test "is given up after three days, the booking kept and the host told", ctx do
      serve(%{}, %{"/me/calendars" => answer(503, "ServiceUnavailable")})
      notify(ctx.integration, "old")

      assert {:snooze, 3600} = check(meta: %{"snoozed" => 75}, inserted_at: hours_ago(71))
      assert cached(ctx.integration) == {"own-default", "old"}
      assert_kept(ctx.meeting, "old", "own-default")

      assert :ok = check(meta: %{"snoozed" => 77}, inserted_at: hours_ago(73))
      assert_kept_and_host_told(ctx.meeting, "old", "own-default")
      assert cached(ctx.integration) == nil
    end
  end

  describe "a moved event" do
    # Graph notifies of both ids, in either order, and the row then shows the
    # new event by the time the old one is reported.
    test "is followed when its new id is reported before the old one is", ctx do
      serve(%{"own-projects" => [booked("new")]})

      notify(ctx.integration, "new")
      assert cached(ctx.integration) == {"own-default", "new"}

      # The check queued when the row changed hands knows the UID. The report,
      # for which it is no longer to be had, leaves the event to that check.
      notify(ctx.integration, "old")
      assert [%{args: %{"uid" => @uid}}] = pending()
      assert :ok = check()

      assert_kept(ctx.meeting, "new", "own-projects")
      assert cached(ctx.integration) == {"own-default", "new"}
    end

    test "is written to under its new id and calendar when the booking changes", ctx do
      with_scoped_config(:tymeslot, :calendar_module, Operations)
      serve(%{"own-projects" => [booked("new")]})
      notify(ctx.integration, "old")
      assert :ok = check()

      test_pid = self()

      expect(Tymeslot.HTTPClientMock, :request, fn :patch, url, _body, _headers, _opts ->
        send(test_pid, {:patched, URI.parse(url).path})
        {:ok, %Req.Response{status: 200, body: Jason.encode!(booked("new"))}}
      end)

      assert :ok =
               perform_job(CalendarEventWorker, %{
                 "action" => "update",
                 "meeting_id" => ctx.meeting.id
               })

      assert_received {:patched, "/v1.0/me/calendars/own-projects/events/new"}
    end

    test "cancels the booking when it is deleted from its new calendar", ctx do
      serve(%{"own-projects" => [booked("new")]})
      notify(ctx.integration, "old")
      assert :ok = check()
      notify(ctx.integration, "new")

      serve(%{})
      notify(ctx.integration, "new")
      assert :ok = check()

      assert_cancelled(ctx.meeting)
    end

    test "takes the Teams room that is the event itself with it", ctx do
      ctx.meeting |> Changeset.change(video_room_id: "old") |> Repo.update!()

      other =
        booking(ctx.integration, "other-old", "own-default", "ical-other",
          video_room_id: "room",
          start_time: ~U[2030-06-05 11:00:00Z],
          end_time: ~U[2030-06-05 12:00:00Z]
        )

      serve(%{
        "own-projects" => [
          booked("new"),
          booked("other-new", %{
            "iCalUId" => "ical-other",
            "start" => %{"dateTime" => "2030-06-05T11:00:00", "timeZone" => "UTC"},
            "end" => %{"dateTime" => "2030-06-05T12:00:00", "timeZone" => "UTC"}
          })
        ]
      })

      notify(ctx.integration, "old")
      notify(ctx.integration, "other-old")
      assert [:ok, :ok] = Enum.map(pending(), &perform/1)

      assert %{provider_event_id: "new", video_room_id: "new"} = Repo.reload!(ctx.meeting)
      assert %{provider_event_id: "other-new", video_room_id: "room"} = Repo.reload!(other)
    end

    test "moves the booking's end when the host changed that along with the calendar", ctx do
      longer =
        booked("new", %{"end" => %{"dateTime" => "2030-06-04T12:30:00", "timeZone" => "UTC"}})

      serve(%{"own-projects" => [longer]})
      notify(ctx.integration, "old")
      assert :ok = check()

      assert Repo.reload!(ctx.meeting).end_time == ~U[2030-06-04 12:30:00Z]
    end

    # A booker's reschedule, written to the event at its new time while the
    # event was being read, is not in what was read.
    test "is not reported moved in time over a write finished during the lookup", ctx do
      earlier =
        booked("new", %{
          "start" => %{"dateTime" => "2030-06-04T09:00:00", "timeZone" => "UTC"},
          "end" => %{"dateTime" => "2030-06-04T10:00:00", "timeZone" => "UTC"}
        })

      serve(%{})
      notify(ctx.integration, "old")
      {:ok, _scheduled} = CalendarJobs.schedule_job(ctx.meeting, "update")

      serve(%{"own-projects" => [earlier]})

      stub(OutlookCalendarAPIMock, :list_calendars, fn integration ->
        Repo.update_all(
          from(j in Oban.Job, where: j.worker == ^inspect(CalendarEventWorker)),
          set: [state: "completed", completed_at: DateTime.utc_now()]
        )

        OutlookCalendarAPI.list_calendars(integration)
      end)

      assert :ok = check()
      assert_kept(ctx.meeting, "new", "own-projects")
    end

    test "is followed into a colleague's calendar", ctx do
      serve(%{"pat-cal" => [booked("new", %{"isOrganizer" => false})]})
      notify(ctx.integration, "old")
      assert :ok = check()

      assert_kept(ctx.meeting, "new", "pat-cal")
    end
  end

  # A colleague invited to the meeting has a copy of it, with its UID.
  test "a booking is kept, and not pointed at the copy, when only a guest's is left", ctx do
    pats =
      booked("pats-copy", %{"isOrganizer" => false, "attendees" => [guest("Pat@example.com")]})

    serve(%{"pat-cal" => [pats]})
    notify(ctx.integration, "old")
    assert :ok = check()

    assert_kept_and_host_told(ctx.meeting, "old", "own-default")
  end

  test "an event that answers again keeps its booking and its row", ctx do
    serve(%{})
    notify(ctx.integration, "old")

    serve(%{"own-default" => [booked("old")]})
    assert :ok = check()

    assert_kept(ctx.meeting, "old", "own-default")
    assert cached(ctx.integration) == {"own-default", "old"}
  end

  # The occurrences are listed in its place, each under an id of its own.
  test "an event the host made a series keeps its booking, not its row", ctx do
    serve(%{"own-default" => [booked("old", %{"type" => "seriesMaster"})]})
    serve_delta([removed("old")])
    assert :ok = DeltaSync.fetch_and_apply(ctx.integration)
    assert :ok = check()

    assert_kept(ctx.meeting, "old", "own-default")
    assert cached(ctx.integration) == nil
  end

  test "no event is looked up for a booking cancelled since", ctx do
    serve(%{})
    notify(ctx.integration, "old")
    ctx.meeting |> Changeset.change(status: :cancelled) |> Repo.update!()

    stub(Tymeslot.HTTPClientMock, :request, fn _method, url, _body, _headers, _opts ->
      flunk("asked Graph for #{url}")
    end)

    assert :ok = check()
    refute_enqueued(worker: EmailWorker)
    assert cached(ctx.integration) == nil
  end

  # Its age is what ends a check Graph never answers.
  for uid <- [@uid, nil] do
    test "a check waiting for days takes in a new report, #{if uid, do: "UID known", else: "no UID"}",
         ctx do
      missing = %{event_id: "old", uid: unquote(uid), cause: :default}
      assert {:ok, job} = CheckOutlookBookingWorker.enqueue(ctx.integration, missing)
      job |> Changeset.change(inserted_at: hours_ago(50)) |> Repo.update!()

      assert {:ok, _job} = CheckOutlookBookingWorker.enqueue(ctx.integration, missing)
      assert [%{id: id}] = pending()
      assert id == job.id
    end
  end

  # --- The account -----------------------------------------------------------

  defp booking(integration, event_id, calendar_id, uid \\ @uid, attrs \\ []) do
    insert(:provider_calendar_event,
      calendar_integration: integration,
      provider_event_id: event_id,
      provider_calendar_id: calendar_id,
      uid: uid
    )

    insert(
      :meeting,
      Keyword.merge(
        [
          organizer_user_id: integration.user_id,
          calendar_integration_id: integration.id,
          provider_event_id: event_id,
          calendar_path: calendar_id,
          status: :confirmed,
          start_time: ~U[2030-06-04 11:00:00Z],
          end_time: ~U[2030-06-04 12:00:00Z],
          seen_calendar_end_time: ~U[2030-06-04 12:00:00Z]
        ],
        attrs
      )
    )
  end

  defp booked(id, extra \\ %{}),
    do: event(id, "Booking", @from, @to, Map.merge(%{"iCalUId" => @uid}, extra))

  defp guest(address), do: %{"emailAddress" => %{"address" => address}, "type" => "required"}

  defp only_default(integration) do
    integration
    |> Changeset.change(calendar_list: Enum.take(calendar_list(), 1))
    |> Repo.update!()
  end

  # Graph over `calendars`, the events each holds. `failing` answers a path
  # with a response of its own, or that of a function, and `listed` are the
  # calendars the account reaches. An own event is read by its id alone, a
  # colleague's only through their calendar.
  defp serve(calendars, failing \\ %{}, listed \\ ["own-default", "own-projects", "pat-cal"]) do
    stub(Tymeslot.HTTPClientMock, :request, fn :get, url, _body, _headers, _opts ->
      %URI{path: "/v1.0" <> path, query: query} = URI.parse(url)
      params = URI.decode_query(query || "")

      case {failing, String.split(path, "/", trim: true)} do
        {_failing, ["me", "calendarView", "delta"]} ->
          assert params["$deltatoken"] == "default"
          page(Process.get(:delta), "next")

        {%{^path => failure}, _segments} ->
          given(failure)

        {_failing, ["me", "calendars"]} ->
          ok(%{"value" => Enum.map(listed, &calendar/1)})

        {_failing, ["me", "calendars", id, "events"]} ->
          ok(%{"value" => Enum.filter(Map.get(calendars, id, []), &matches?(&1, params))})

        {_failing, ["me", "calendars", id, "events", event_id]} ->
          read(Map.get(calendars, id, []), event_id)

        {_failing, ["me", "events", event_id]} ->
          calendars |> Map.delete("pat-cal") |> Map.values() |> Enum.concat() |> read(event_id)
      end
    end)
  end

  defp given(answer) when is_function(answer), do: answer.()
  defp given(answer), do: answer

  # What the default calendar's delta reports, whatever `serve/3` answers.
  defp serve_delta(events), do: Process.put(:delta, events)

  defp calendar("pat-cal"),
    do: %{
      "id" => "pat-cal",
      "canEdit" => true,
      "owner" => %{"name" => "Pat Principal", "address" => "pat@example.com"}
    }

  defp calendar(id),
    do: %{"id" => id, "canEdit" => true, "owner" => %{"address" => "host@example.com"}}

  defp matches?(event, %{"$filter" => filter}), do: filter == "iCalUId eq '#{event["iCalUId"]}'"

  defp read(events, event_id) do
    case Enum.find(events, &(&1["id"] == event_id)) do
      nil -> answer(404, "ErrorItemNotFound")
      event -> ok(event)
    end
  end

  defp ok(body), do: {:ok, %Req.Response{status: 200, body: Jason.encode!(body)}}

  defp answer(status, code),
    do:
      {:ok,
       %Req.Response{
         status: status,
         body: Jason.encode!(%{"error" => %{"code" => code, "message" => "No."}})
       }}

  defp removed(id), do: %{"id" => id, "@removed" => %{"reason" => "deleted"}}

  # --- The jobs --------------------------------------------------------------

  defp report_gone(%{path: :notification, integration: integration}),
    do: notify(integration, "old")

  defp report_gone(%{path: :delta, integration: integration}) do
    serve_delta([removed("old")])
    assert :ok = DeltaSync.fetch_and_apply(integration)
  end

  defp notify(integration, event_id) do
    assert :ok =
             perform_job(SyncOutlookCalendarWorker, %{
               "calendar_integration_id" => integration.id,
               "graph_resource_id" => event_id
             })
  end

  # A check a feed of Pat's calendar asked for.
  defp feed_check(integration, event_id, uid) do
    {:ok, job} =
      CheckOutlookBookingWorker.enqueue(integration, %{
        event_id: event_id,
        uid: uid,
        cause: {:calendar, "pat-cal"}
      })

    assert {:snooze, _seconds} = perform(job)
    perform(job, inserted_at: hours_ago(73))
  end

  defp pending, do: all_enqueued(worker: CheckOutlookBookingWorker)

  defp check(opts \\ []) do
    assert [job | _later] = pending()
    perform(job, opts)
  end

  defp perform(job, opts \\ []) do
    result = perform_job(CheckOutlookBookingWorker, job.args, opts)
    unless match?({:snooze, _seconds}, result), do: Repo.delete!(job)
    result
  end

  defp hours_ago(hours), do: DateTime.add(DateTime.utc_now(), -hours, :hour)

  # --- What it left ----------------------------------------------------------

  defp cached(integration) do
    case ProviderCalendarEventQueries.get_by_uid(integration.id, @uid) do
      {:ok, row} -> {row.provider_calendar_id, row.provider_event_id}
      {:error, :not_found} -> nil
    end
  end

  defp sync_failures(integration) do
    Repo.one(
      from h in IntegrationHealthStateSchema,
        where: h.integration_type == :calendar and h.integration_id == ^integration.id,
        select: h.consecutive_sync_failures
    ) || 0
  end

  defp assert_cancelled(meeting) do
    assert %{status: :cancelled, calendar_sync_status: :externally_deleted} =
             Repo.reload!(meeting)

    assert_enqueued(
      worker: EmailWorker,
      args: %{"action" => "send_cancellation_emails", "meeting_id" => meeting.id}
    )
  end

  defp assert_kept(meeting, event_id, calendar_path) do
    assert_stands(meeting, event_id, calendar_path)
    refute_enqueued(worker: EmailWorker)
  end

  defp assert_kept_and_host_told(meeting, event_id, calendar_path) do
    assert_stands(meeting, event_id, calendar_path)
    assert [%{args: args}] = all_enqueued(worker: EmailWorker)

    assert args == %{
             "action" => "send_external_booking_change",
             "meeting_id" => meeting.id,
             "discrepancy" => "deleted"
           }
  end

  defp assert_stands(meeting, event_id, calendar_path) do
    assert %{
             status: :confirmed,
             calendar_sync_status: nil,
             provider_event_id: ^event_id,
             calendar_path: ^calendar_path
           } = Repo.reload!(meeting)
  end
end
