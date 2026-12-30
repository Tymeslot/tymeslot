defmodule Tymeslot.Workers.SyncOutlookCalendarWorkerTest do
  use Tymeslot.DataCase, async: false

  @moduletag :workers
  @moduletag :calendar
  @moduletag sync: [:mox_global, :migrations]

  use Oban.Testing, repo: Tymeslot.Repo
  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Oban.Job
  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Integrations.HealthCheck.Monitor
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.SyncOutlookCalendarWorker

  # Use global mode so mocks are visible from the circuit breaker GenServer process
  setup :set_mox_global
  setup :verify_on_exit!

  defp outlook_integration(attrs \\ []) do
    defaults = [
      provider: "outlook",
      access_token_encrypted: Encryption.encrypt("test-access-token"),
      refresh_token_encrypted: Encryption.encrypt("test-refresh-token"),
      token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
    ]

    insert(:calendar_integration, Keyword.merge(defaults, attrs))
  end

  describe "perform/1 - integration not found" do
    test "discards job when integration does not exist" do
      assert {:discard, "Integration not found"} =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => 999_999_999,
                 "graph_resource_id" => "some-resource-id"
               })
    end
  end

  describe "perform/1 - missing graph_resource_id" do
    test "discards job when graph_resource_id is absent" do
      integration = outlook_integration()

      assert {:discard, "graph_resource_id required — Outlook syncs are webhook-driven"} =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id
               })
    end
  end

  describe "perform/1 - unauthorized" do
    test "discards rather than retrying on an auth error from the event fetch" do
      integration = outlook_integration()

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok, %{status: 401, body: ~s({"error":"unauthorized"})}}
      end)

      assert {:discard, _reason} =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "graph_resource_id" => "event-abc-123"
               })
    end
  end

  describe "perform/1 - circuit breaker open" do
    test "snoozes for 120 seconds when circuit is open" do
      integration = outlook_integration()

      # Trip the circuit breaker by making enough failing calls through it.
      # The outlook breaker has failure_threshold: 5. A raised exception is
      # never classified as a provider failure (it says nothing about the
      # provider's health), so a real provider-error shape is needed here.
      for _n <- 1..6 do
        CalendarCircuitBreaker.call(:outlook, fn -> {:provider_error, :simulated_failure} end)
      end

      # No request is expected: an open breaker spares Graph the call.
      assert {:snooze, 120} =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "graph_resource_id" => "event-abc-123"
               })

      # Reset to avoid polluting other tests
      CalendarCircuitBreaker.reset(:outlook)
    end

    # A snooze costs no attempt, so without a bound a breaker that never
    # closes keeps the job snoozing for ever.
    test "fails once the snooze bound is reached" do
      integration = outlook_integration()

      for _n <- 1..6 do
        CalendarCircuitBreaker.call(:outlook, fn -> {:provider_error, :simulated_failure} end)
      end

      on_exit(fn -> CalendarCircuitBreaker.reset(:outlook) end)

      args = %{
        "calendar_integration_id" => integration.id,
        "graph_resource_id" => "event-abc-123"
      }

      assert {:snooze, 120} =
               perform_job(SyncOutlookCalendarWorker, args, meta: %{"snoozed" => 10})

      assert {:error, reason} =
               perform_job(SyncOutlookCalendarWorker, args, meta: %{"snoozed" => 11})

      assert reason =~ "did not recover"
    end
  end

  describe "perform/1 - Microsoft in trouble" do
    # Graph is asked five times in all: the sixth notification waits.
    test "repeated failures of the event read open the breaker, which spares Graph the next" do
      expect(Tymeslot.HTTPClientMock, :request, 5, fn :get, _url, _body, _headers, _opts ->
        {:ok, %{status: 503, body: ""}}
      end)

      for n <- 1..5 do
        assert {:error, :server_error} = notify_of_event(outlook_integration(), "event-503-#{n}")
      end

      assert %{status: :open} = CalendarCircuitBreaker.status(:outlook)
      assert {:snooze, 120} = notify_of_event(outlook_integration(), "event-503-6")
    end

    # Each answers, so none of them says that Graph is down for everybody.
    test "throttled mailboxes, deleted events and refused sign-ins leave the breaker closed" do
      for status <- [429, 404, 401] do
        stub(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
          {:ok, %{status: status, body: ""}}
        end)

        for n <- 1..6, do: notify_of_event(outlook_integration(), "event-#{status}-#{n}")

        assert %{status: :closed, failure_count: 0} = CalendarCircuitBreaker.status(:outlook)
      end
    end

    test "a token refresh that fails for the moment is retried, the calendar left connected" do
      with_scoped_config(:tymeslot,
        outlook_oauth: [client_id: "client", client_secret: "secret", state_secret: "state"]
      )

      integration = outlook_integration(token_expires_at: DateTime.add(DateTime.utc_now(), -60))

      expect(Tymeslot.HTTPClientMock, :request, fn :post, url, _body, _headers, _opts ->
        assert URI.parse(url).host == "login.microsoftonline.com"
        {:ok, %{status: 503, body: ""}}
      end)

      assert {:error, :network_error} = notify_of_event(integration, "event-refresh-503")

      refute Repo.reload!(integration).needs_reauth
      assert health(integration).consecutive_sync_failures == 1
    end

    defp notify_of_event(integration, graph_resource_id) do
      perform_job(SyncOutlookCalendarWorker, %{
        "calendar_integration_id" => integration.id,
        "graph_resource_id" => graph_resource_id
      })
    end
  end

  describe "perform/1 - all-day events" do
    test "caches multi-day all-day event with all_day: true and UTC-midnight timestamps" do
      integration = outlook_integration()

      graph_event_json =
        Jason.encode!(%{
          "id" => "outlook-allday-1",
          "iCalUId" => "allday-uid@outlook.com",
          "subject" => "Holiday",
          "isAllDay" => true,
          "start" => %{"dateTime" => "2026-04-07T00:00:00.0000000", "timeZone" => "UTC"},
          "end" => %{"dateTime" => "2026-04-11T00:00:00.0000000", "timeZone" => "UTC"},
          "showAs" => "free",
          "attendees" => [],
          "type" => "singleInstance"
        })

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok, %{status: 200, body: graph_event_json}}
      end)

      assert :ok =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "graph_resource_id" => "outlook-allday-1"
               })

      cached =
        Repo.get_by(
          Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema,
          provider_event_id: "outlook-allday-1"
        )

      assert cached.all_day == true
      assert cached.summary == "Holiday"
      assert cached.start_date == ~D[2026-04-07]
      assert cached.end_date == ~D[2026-04-11]
      assert cached.transparency == "transparent"
      assert cached.provider_calendar_id == "primary"
    end
  end

  describe "perform/1 - the event's zone" do
    # The fetch asks Graph for UTC timing, so `start.timeZone` reads UTC for
    # every event; Graph returns the zone the event was created in only when
    # it is selected, as the stub does.
    test "caches the zone the event was created in, not the UTC its timing is read in" do
      integration = outlook_integration()

      expect(Tymeslot.HTTPClientMock, :request, fn :get, url, _body, _headers, opts ->
        selected = inspect({url, opts}) =~ "originalStartTimeZone"

        graph_event =
          Map.merge(
            %{
              "id" => "outlook-berlin-1",
              "iCalUId" => "berlin-uid@outlook.com",
              "subject" => "Weekly sync",
              "isAllDay" => false,
              "start" => %{"dateTime" => "2026-04-10T07:00:00.0000000", "timeZone" => "UTC"},
              "end" => %{"dateTime" => "2026-04-10T08:00:00.0000000", "timeZone" => "UTC"},
              "showAs" => "busy",
              "attendees" => [],
              "type" => "singleInstance"
            },
            if(selected, do: %{"originalStartTimeZone" => "W. Europe Standard Time"}, else: %{})
          )

        {:ok, %{status: 200, body: Jason.encode!(graph_event)}}
      end)

      assert :ok =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "graph_resource_id" => "outlook-berlin-1"
               })

      cached =
        Repo.get_by(
          Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema,
          provider_event_id: "outlook-berlin-1"
        )

      assert cached.timezone == "Europe/Berlin"
    end
  end

  describe "perform/1 - the event's description" do
    # Graph returns only the fields the request's `$select` names, as the
    # stub does.
    test "caches the description of an event edited in Outlook" do
      integration = outlook_integration()

      graph_event = %{
        "id" => "outlook-described-1",
        "iCalUId" => "described-uid@outlook.com",
        "subject" => "Quarterly review",
        "body" => %{"contentType" => "text", "content" => "Agenda: budget"},
        "isAllDay" => false,
        "start" => %{"dateTime" => "2026-04-10T07:00:00.0000000", "timeZone" => "UTC"},
        "end" => %{"dateTime" => "2026-04-10T08:00:00.0000000", "timeZone" => "UTC"},
        "showAs" => "busy",
        "type" => "singleInstance"
      }

      expect(Tymeslot.HTTPClientMock, :request, fn :get, url, _body, _headers, _opts ->
        select = URI.decode_query(URI.parse(url).query || "")["$select"]
        selected = Map.take(graph_event, String.split(select || "", ","))
        {:ok, %{status: 200, body: Jason.encode!(selected)}}
      end)

      assert :ok =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "graph_resource_id" => "outlook-described-1"
               })

      cached =
        Repo.get_by(
          Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema,
          provider_event_id: "outlook-described-1"
        )

      assert cached.description == "Agenda: budget"
    end
  end

  describe "perform/1 - nil default_booking_calendar_id" do
    test "caches event with provider_calendar_id 'primary' when default_booking_calendar_id is nil" do
      integration = outlook_integration(default_booking_calendar_id: nil)

      graph_event_json =
        Jason.encode!(%{
          "id" => "outlook-no-cal-1",
          "iCalUId" => "no-cal-uid@outlook.com",
          "subject" => "Meeting",
          "isAllDay" => false,
          "start" => %{"dateTime" => "2026-04-10T10:00:00.0000000", "timeZone" => "UTC"},
          "end" => %{"dateTime" => "2026-04-10T11:00:00.0000000", "timeZone" => "UTC"},
          "showAs" => "busy",
          "attendees" => [],
          "type" => "singleInstance"
        })

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok, %{status: 200, body: graph_event_json}}
      end)

      assert :ok =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "graph_resource_id" => "outlook-no-cal-1"
               })

      cached =
        Repo.get_by(
          Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema,
          provider_event_id: "outlook-no-cal-1"
        )

      assert %{provider_calendar_id: "primary"} = cached
    end
  end

  describe "perform/1 - a booking calendar another person shares" do
    test "files the event under the account's default calendar, not the booking calendar" do
      integration =
        outlook_integration(
          default_booking_calendar_id: "pat-cal",
          calendar_list: [
            %{"id" => "own-default", "primary" => true, "selected" => true},
            %{
              "id" => "pat-cal",
              "selected" => true,
              "owner_name" => "Pat Principal",
              "owner_address" => "pat@example.com"
            }
          ]
        )

      graph_event_json =
        Jason.encode!(%{
          "id" => "outlook-own-1",
          "iCalUId" => "own-uid@outlook.com",
          "subject" => "Meeting",
          "isAllDay" => false,
          "start" => %{"dateTime" => "2026-04-10T10:00:00.0000000", "timeZone" => "UTC"},
          "end" => %{"dateTime" => "2026-04-10T11:00:00.0000000", "timeZone" => "UTC"},
          "showAs" => "busy",
          "attendees" => [],
          "type" => "singleInstance"
        })

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok, %{status: 200, body: graph_event_json}}
      end)

      assert :ok =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "graph_resource_id" => "outlook-own-1"
               })

      assert %{provider_calendar_id: "own-default"} =
               Repo.get_by(
                 Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema,
                 provider_event_id: "outlook-own-1"
               )
    end
  end

  describe "perform/1 - event deletion (404)" do
    test "removes cached event and returns :ok when Graph returns 404" do
      integration = outlook_integration()

      insert(:provider_calendar_event,
        calendar_integration: integration,
        provider_event_id: "deleted-event-123",
        uid: "ical-uid-deleted@test"
      )

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok, %{status: 404, body: ~s({"error":"not_found"})}}
      end)

      assert :ok =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "graph_resource_id" => "deleted-event-123"
               })

      # The cached event IS removed because handle_event_deleted is reached
      remaining =
        Repo.all(
          from e in Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema,
            where:
              e.calendar_integration_id == ^integration.id and
                e.provider_event_id == "deleted-event-123"
        )

      assert Enum.empty?(remaining)
    end
  end

  describe "perform/1 - rate limited (429)" do
    test "waits as long as Microsoft asks when renewing the token is what it limits" do
      with_scoped_config(:tymeslot,
        outlook_oauth: [client_id: "outlook-id", client_secret: "outlook-secret"]
      )

      integration =
        outlook_integration(
          token_expires_at: DateTime.add(DateTime.utc_now(:second), -60, :second)
        )

      expect(Tymeslot.HTTPClientMock, :request, fn :post, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 429, headers: %{"retry-after" => ["45"]}, body: ""}}
      end)

      assert {:snooze, 45} =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "graph_resource_id" => "event-abc-123"
               })

      refute Repo.reload!(integration).needs_reauth
    end

    test "snoozes for the server-provided Retry-After duration" do
      integration = outlook_integration()

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok, %{status: 429, body: "", headers: %{"retry-after" => ["45"]}}}
      end)

      assert {:snooze, 45} =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "graph_resource_id" => "event-throttled-1"
               })

      CalendarCircuitBreaker.reset(:outlook)
    end

    test "snoozes with the default delay when no Retry-After header is present" do
      integration = outlook_integration()

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok, %{status: 429, body: ""}}
      end)

      assert {:snooze, 120} =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "graph_resource_id" => "event-throttled-2"
               })

      CalendarCircuitBreaker.reset(:outlook)
    end

    # Graph throttling us is not this integration's mailbox failing, and the
    # job has not finished either — it is coming back. Counting a snooze would
    # let a busy tenant raise a badge on an account nothing is wrong with.
    test "a snooze is neither a failed nor a completed sync" do
      integration = outlook_integration()

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok, %{status: 429, body: ""}}
      end)

      assert {:snooze, _seconds} =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "graph_resource_id" => "event-throttled-3"
               })

      assert health(integration).consecutive_sync_failures == 0

      CalendarCircuitBreaker.reset(:outlook)
    end
  end

  describe "perform/1 - health state" do
    test "counts a failed fetch, and a completed one clears the streak" do
      integration = outlook_integration()

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok, %{status: 500, body: ~s({"error":"server_error"})}}
      end)

      assert {:error, _reason} =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "graph_resource_id" => "event-health-1"
               })

      assert health(integration).consecutive_sync_failures == 1

      CalendarCircuitBreaker.reset(:outlook)

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok,
         %{
           status: 200,
           body:
             Jason.encode!(%{
               "id" => "event-health-1",
               "subject" => "Standup",
               "start" => %{"dateTime" => "2026-09-10T09:00:00.0000000", "timeZone" => "UTC"},
               "end" => %{"dateTime" => "2026-09-10T09:15:00.0000000", "timeZone" => "UTC"}
             })
         }}
      end)

      assert :ok =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "graph_resource_id" => "event-health-1"
               })

      assert health(integration).consecutive_sync_failures == 0
    end

    # An event the cache never received is not a completed sync: the job
    # retries, and the streak counts it instead of being cleared.
    test "a failed cache write fails the job and counts as a failed sync" do
      integration = outlook_integration()

      # Every new cache row is refused. The sandbox rolls the constraint back
      # with the test, and this module is not async, so no other test sees it.
      Repo.query!("""
      ALTER TABLE provider_calendar_events
        ADD CONSTRAINT refuse_new_rows_in_test CHECK (false) NOT VALID
      """)

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok,
         %{
           status: 200,
           body:
             Jason.encode!(%{
               "id" => "event-health-3",
               "subject" => "Standup",
               "start" => %{"dateTime" => "2026-09-10T09:00:00.0000000", "timeZone" => "UTC"},
               "end" => %{"dateTime" => "2026-09-10T09:15:00.0000000", "timeZone" => "UTC"}
             })
         }}
      end)

      assert {:error, :cache_write_failed} =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "graph_resource_id" => "event-health-3"
               })

      assert health(integration).consecutive_sync_failures == 1
      assert Repo.reload!(integration).last_external_sync_at == integration.last_external_sync_at
    end

    # A 401 is discarded, and error tracking never records a discard,
    # so the streak is the only thing that reports an account Graph has stopped
    # accepting. Reporting it as a completed sync would have cleared one.
    test "counts a discarded auth failure rather than clearing the streak" do
      integration = outlook_integration()

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok, %{status: 401, body: ~s({"error":"unauthorized"})}}
      end)

      assert {:discard, _reason} =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "graph_resource_id" => "event-health-2"
               })

      assert health(integration).consecutive_sync_failures == 1
    end
  end

  # One job per Graph notification: a waiting one absorbs a burst, since it
  # reads the event when it runs, but one that has already read it must not
  # swallow a later edit.
  describe "uniqueness" do
    defp notify(integration_id, resource_id) do
      %{"calendar_integration_id" => integration_id, "graph_resource_id" => resource_id}
      |> SyncOutlookCalendarWorker.new()
      |> Oban.insert()
    end

    test "a notification while a job for the event still waits is folded into it" do
      assert {:ok, %Job{conflict?: false}} = notify(1, "event-1")
      assert {:ok, %Job{conflict?: true}} = notify(1, "event-1")
    end

    test "a notification after the event's job has run is a job of its own" do
      assert {:ok, %Job{id: first_id, conflict?: false}} = notify(1, "event-1")

      Repo.update_all(where(Job, id: ^first_id),
        set: [state: "completed", completed_at: DateTime.utc_now()]
      )

      assert {:ok, %Job{conflict?: false}} = notify(1, "event-1")
    end
  end

  defp health(integration), do: Monitor.get_state(:calendar, integration.id, integration.user_id)
end
