defmodule Tymeslot.Integrations.Calendar.FailureLogLevelTest do
  @moduledoc """
  How a failed calendar call is logged: once per failure, as a warning when
  it is a server or a setup nobody here can fix, and as an error when nobody
  anticipated the reason.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :integrations

  import Mox
  import Tymeslot.CalDAVSyncTestFixtures
  import Tymeslot.ConfigTestHelpers

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Integrations.Calendar.CalDAV.Client
  alias Tymeslot.Integrations.Calendar.CalDAV.Events
  alias Tymeslot.Integrations.Calendar.CalDAV.Sync, as: CalDAVSync
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CircuitBreaker
  alias Tymeslot.Integrations.Calendar.Google.CalendarAPI
  alias Tymeslot.Integrations.Calendar.Google.SyncCycle
  alias Tymeslot.Integrations.Calendar.Providers.ProviderAdapter
  alias Tymeslot.Integrations.Calendar.Runtime.EventsRead
  alias Tymeslot.Integrations.Shared.ProviderBreakers
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.LogCapture

  @empty_multistatus ~s(<?xml version="1.0"?><multistatus xmlns="DAV:"></multistatus>)

  # What the provider is about to answer, handed over in the client.
  defmodule AnsweringProvider do
    @spec list_events(map(), keyword()) :: term()
    def list_events(%{answer: answer}, _opts), do: answer
  end

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})
    LogCapture.attach(scope: :test)
    :ok
  end

  defp integration(attrs) do
    inserted = insert(:calendar_integration, attrs)
    {:ok, loaded} = CalendarIntegrationQueries.get(inserted.id)
    loaded
  end

  # Every line about a failure so far, as `{level, message}`, oldest first.
  # The lines about each HTTP request and its retries are not among them.
  defp failure_lines do
    for %{level: level, msg: msg} <- LogCapture.drain(),
        message = LogCapture.message_text(msg),
        message not in ["HTTP request issue", "Retry attempts exhausted"],
        do: {level, message}
  end

  defp answer(status, body \\ "") do
    ReqTest.stub(:tymeslot_http, fn conn ->
      conn
      |> Conn.put_resp_header("content-type", "application/xml")
      |> Conn.send_resp(status, body)
    end)
  end

  describe "a call through a provider's breaker" do
    test "is a warning for a missing event and an error for an unknown reason" do
      assert {:error, :not_found} =
               CircuitBreaker.with_breaker(:google, [], fn -> {:error, :not_found} end)

      assert [{:warning, missing}] = failure_lines()
      assert missing =~ "Operation failed"

      assert {:error, :boom, "?"} =
               CircuitBreaker.with_breaker(:google, [], fn -> {:error, :boom, "?"} end)

      assert [{:error, unknown}] = failure_lines()
      assert unknown =~ "Operation failed"
    end
  end

  describe "a CalDAV sync" do
    setup do
      %{
        integration:
          integration(provider: "caldav", caldav_sync_tier: 3, calendar_paths: [path1()])
      }
    end

    test "of a server that is down is one warning", %{integration: integration} do
      answer(503)

      assert {:error, :service_unavailable} = CalDAVSync.run(integration, true)
      assert failure_lines() == [{:warning, "CalDAV sync failed"}]
    end

    test "leaves an open breaker to the job that snoozes on it", %{integration: integration} do
      %{provider: provider} = Client.client_for_integration(integration)
      {key, host} = CircuitBreaker.breaker_key(provider, integration.base_url)

      for _attempt <- 1..CircuitBreaker.get_config(key).failure_threshold do
        ProviderBreakers.call_with_host(:calendar, key, host, fn -> {:provider_error, :down} end)
      end

      LogCapture.drain()

      for force_full_fetch? <- [true, false] do
        assert {:error, :circuit_open} = CalDAVSync.run(integration, force_full_fetch?)
      end

      assert failure_lines() == []
    end

    test "refusing a bulk deletion is the reconciler's one warning", %{integration: integration} do
      starts = DateTime.add(DateTime.utc_now(), 30, :day)

      insert(:provider_calendar_event,
        calendar_integration: integration,
        provider: "caldav",
        provider_calendar_id: path1(),
        provider_event_id: "#{path1()}cached.ics",
        start_at: starts,
        end_at: DateTime.add(starts, 1, :hour),
        # Inside the grace period.
        synced_at: DateTime.add(DateTime.utc_now(), -1, :hour)
      )

      answer(207, @empty_multistatus)

      assert {:error, :suspicious_bulk_deletion} = CalDAVSync.run(integration, true)
      assert [{:warning, refusal}] = failure_lines()
      refute refusal =~ "token NOT updated"
    end

    test "that cannot read a calendar shared as busy times is one warning" do
      shared = %{id: path1(), path: path1(), selected: true, free_busy_only: true}

      integration =
        integration(
          provider: "caldav",
          caldav_sync_tier: 3,
          calendar_paths: [path1()],
          calendar_list: [shared]
        )

      answer(503)

      assert {:error, {:free_busy_unreadable, _reason}} = CalDAVSync.run(integration, false)
      assert failure_lines() == [{:warning, "CalDAV sync failed"}]
    end

    test "names its integration on the line about its retries", %{integration: %{id: id} = row} do
      answer(503)
      client = Client.client_for_integration(row)
      now = DateTime.utc_now()

      assert {:error, :service_unavailable} =
               Events.fetch_events(client, path1(), now, DateTime.add(now, 1, :day),
                 retry_opts: [initial_delay: 0, jitter: 0.0]
               )

      assert %{meta: %{calendar_integration_id: ^id}} =
               LogCapture.await_log("Retry attempts exhausted")
    end
  end

  describe "a Google sync" do
    setup do
      %{
        integration:
          integration(
            provider: "google",
            google_sync_token: "valid-token",
            default_booking_calendar_id: "primary",
            access_token_encrypted: Encryption.encrypt("token"),
            token_expires_at: DateTime.add(DateTime.utc_now(), 3600),
            calendar_list: [
              %{"id" => "primary", "selected" => true, "name" => "Primary"},
              %{"id" => "work", "selected" => true, "name" => "Work"}
            ]
          )
      }
    end

    for {reason, level} <- [network_error: :warning, refused: :error] do
      test "that fails with #{inspect(reason)} is logged at #{level}", %{integration: integration} do
        expect(GoogleCalendarAPIMock, :list_events_incremental, fn _integration ->
          {:error, unquote(reason), "What Google said"}
        end)

        assert {:error, _reason} = SyncCycle.run(integration)
        assert failure_lines() == [{unquote(level), "Google Calendar read failed"}]
      end
    end

    for {answer, level} <- [
          {{:error, :network_error, "Connection refused"}, :warning},
          {{:error, :refused, "Bad Request"}, :error},
          {{:error, :timeout}, :warning}
        ] do
      test "whose second calendar answers #{inspect(answer)} is logged at #{level}",
           %{integration: integration} do
        expect(GoogleCalendarAPIMock, :list_events_incremental, fn _integration ->
          {:ok, %{events: [], next_sync_token: "next"}}
        end)

        expect(GoogleCalendarAPIMock, :list_events, fn _integration, "work", _start, _end ->
          unquote(Macro.escape(answer))
        end)

        assert {:error, _reason} = SyncCycle.run(integration)
        assert failure_lines() == [{unquote(level), "Google Calendar secondary sync failed"}]
      end
    end

    test "leaves logging a failed read to the cycle", %{integration: integration} do
      answer(500)

      assert {:error, _type, _message} = CalendarAPI.list_events_incremental(integration)
      assert {:error, _type, _message} = CalendarAPI.bootstrap_sync(integration)

      assert Enum.filter(failure_lines(), fn {_level, line} -> line =~ "Operation failed" end) ==
               []
    end
  end

  describe "a live read" do
    defp client(answer) do
      %{
        provider_type: :fake,
        provider_module: AnsweringProvider,
        client: %{calendar_path: "/cal/a", answer: answer}
      }
    end

    test "logs an outage as warnings only, at every layer it passes" do
      now = DateTime.utc_now()
      later = DateTime.add(now, 1, :day)

      for answer <- [{:error, :timeout}, {:error, :network_error, "Connection refused"}] do
        assert ProviderAdapter.get_events(client(answer), now, later) == answer
        assert [{:warning, "Failed to get events in range"}] = failure_lines()

        EventsRead.fetch_events_with_fallback(client(answer), now, later)
        lines = failure_lines()
        assert {:warning, "Fallback also failed for calendar"} in lines
        assert {:warning, "Failed to fetch from calendar"} in lines
        assert Enum.reject(lines, &match?({:warning, _line}, &1)) == []
      end
    end

    test "logs an unknown reason as an error at every layer it passes" do
      now = DateTime.utc_now()
      later = DateTime.add(now, 1, :day)

      for answer <- [{:error, :boom}, {:error, :boom, "?"}] do
        assert ProviderAdapter.get_events(client(answer), now, later) == answer
        assert [{:error, "Failed to get events in range"}] = failure_lines()

        EventsRead.fetch_events_with_fallback(client(answer), now, later)
        lines = failure_lines()
        assert {:error, "Fallback also failed for calendar"} in lines
        assert {:error, "Failed to fetch from calendar"} in lines
      end
    end
  end
end
