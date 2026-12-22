defmodule Tymeslot.Infrastructure.MetricsTest do
  use ExUnit.Case, async: false

  @moduletag :infrastructure
  @moduletag sync: [:logger, :telemetry, :breaker, :app_env]

  import Tymeslot.AdminAlertsCaptureHelpers

  alias Tymeslot.Infrastructure.Logging.Redactor
  alias Tymeslot.Infrastructure.Metrics
  alias Tymeslot.Test.LogCapture

  setup do
    # Detach any handlers from previous test runs to avoid :already_exists errors
    test_handler = "metrics-test-handler-#{System.unique_integer([:positive])}"
    %{handler_id: test_handler}
  end

  describe "emit_calendar_operation/3" do
    test "emits telemetry event receivable by test handler", %{handler_id: handler_id} do
      ref = make_ref()
      parent = self()

      :telemetry.attach(
        handler_id,
        [:tymeslot, :calendar, :list_events],
        fn event, measurements, metadata, _config ->
          send(parent, {:telemetry, ref, event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Metrics.emit_calendar_operation(:list_events, %{provider: :google}, %{duration: 100})

      assert_receive {:telemetry, ^ref, [:tymeslot, :calendar, :list_events], %{duration: 100},
                      %{provider: :google}}
    end
  end

  describe "time_operation/3" do
    test "measures duration, emits success event, returns result", %{handler_id: handler_id} do
      ref = make_ref()
      parent = self()

      :telemetry.attach(
        handler_id,
        [:tymeslot, :calendar, :sync],
        fn _event, measurements, metadata, _config ->
          send(parent, {:telemetry, ref, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      result = Metrics.time_operation(:sync, %{provider: :caldav}, fn -> {:ok, :synced} end)

      assert result == {:ok, :synced}

      assert_receive {:telemetry, ^ref, measurements, metadata}
      assert is_number(measurements.duration)
      assert measurements.duration >= 0
      assert metadata.status == :success
      assert metadata.provider == :caldav
    end

    test "an {:error, _} return is recorded as a failure, not a success", %{
      handler_id: handler_id
    } do
      ref = make_ref()
      parent = self()

      :telemetry.attach(
        handler_id,
        [:tymeslot, :calendar, :update_event],
        fn _event, measurements, metadata, _config ->
          send(parent, {:telemetry, ref, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      result =
        Metrics.time_operation(:update_event, %{}, fn -> {:error, "Unexpected status: 409"} end)

      assert result == {:error, "Unexpected status: 409"}

      assert_receive {:telemetry, ^ref, _measurements, metadata}
      assert metadata.status == :error
      assert metadata.error =~ "409"
    end

    test "on exception, emits error event and reraises", %{handler_id: handler_id} do
      ref = make_ref()
      parent = self()

      :telemetry.attach(
        handler_id,
        [:tymeslot, :calendar, :failing_op],
        fn _event, measurements, metadata, _config ->
          send(parent, {:telemetry, ref, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      assert_raise RuntimeError, "test error", fn ->
        Metrics.time_operation(:failing_op, %{}, fn -> raise "test error" end)
      end

      assert_receive {:telemetry, ^ref, measurements, metadata}
      assert metadata.status == :error
      assert metadata.error =~ ~s(%RuntimeError{message: "test error"})
      assert is_number(measurements.duration)
    end
  end

  describe "time_operation/4" do
    test "emits under the prefix it is given", %{handler_id: handler_id} do
      parent = self()

      :telemetry.attach(
        handler_id,
        [:tymeslot, :video, :delete_room],
        fn event, _measurements, metadata, _config ->
          send(parent, {:telemetry, event, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      assert :ok =
               Metrics.time_operation(:delete_room, %{provider: :zoom}, fn -> :ok end,
                 prefix: [:tymeslot, :video]
               )

      assert_received {:telemetry, [:tymeslot, :video, :delete_room],
                       %{provider: :zoom, status: :success}}
    end
  end

  describe "time_operation/3 error metadata" do
    setup %{handler_id: handler_id} do
      parent = self()

      :telemetry.attach(
        handler_id,
        [:tymeslot, :calendar, :redacted_op],
        fn _event, _measurements, metadata, _config -> send(parent, {:metadata, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)
    end

    test "redacts a credential inside an {:error, _} reason" do
      Metrics.time_operation(:redacted_op, %{}, fn ->
        {:error, %{"error" => "invalid_grant", "access_token" => "at-leak"}}
      end)

      assert_receive {:metadata, %{status: :error, error: error}}
      assert error =~ "invalid_grant"
      refute error =~ "at-leak"
    end

    test "redacts a credential inside a raised exception" do
      assert_raise RuntimeError, fn ->
        Metrics.time_operation(:redacted_op, %{}, fn ->
          raise "upstream said Bearer bt-leak"
        end)
      end

      assert_receive {:metadata, %{status: :error, error: error}}
      assert error =~ "RuntimeError"
      refute error =~ "bt-leak"
    end
  end

  describe "track_http_request/4" do
    test "emits [:tymeslot, :http, :request] with correct data", %{handler_id: handler_id} do
      ref = make_ref()
      parent = self()

      :telemetry.attach(
        handler_id,
        [:tymeslot, :http, :request],
        fn _event, measurements, metadata, _config ->
          send(parent, {:telemetry, ref, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Metrics.track_http_request("GET", "https://api.zoom.us/v2/meetings", 200, 150.5)

      assert_receive {:telemetry, ^ref, %{duration: 150.5},
                      %{method: "GET", status_code: 200, url: url}}

      assert url == "https://api.zoom.us/v2/meetings"
    end
  end

  describe "track_circuit_breaker_state/3" do
    setup :capture_admin_alerts

    test "emits state change event", %{handler_id: handler_id} do
      ref = make_ref()
      parent = self()

      :telemetry.attach(
        handler_id,
        [:tymeslot, :circuit_breaker, :state_change],
        fn _event, _measurements, metadata, _config ->
          send(parent, {:telemetry, ref, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Metrics.track_circuit_breaker_state(:my_breaker, :closed, :open)

      assert_receive {:telemetry, ^ref,
                      %{breaker: :my_breaker, old_state: :closed, new_state: :open}}

      # The application's own handler raises an operator alert for the opened
      # breaker from a task; it is waited for here so it cannot log into a
      # later test.
      assert_receive {:send_alert, :circuit_breaker_open, %{breaker: "my_breaker"}}
    end

    test "a customer's host reaches the operator's alert but not the log" do
      LogCapture.attach()
      host = "cloud.jane-doe.example"
      name = {:via, Registry, {SomeRegistry, {:calendar, :caldav, host}}}

      Metrics.track_circuit_breaker_state(name, :closed, :open)

      event = LogCapture.await_log("Circuit breaker state changed")
      refute LogCapture.dump(event) =~ host
      assert event.meta.breaker =~ Redactor.fingerprint(host)

      assert_receive {:send_alert, :circuit_breaker_open, alert}
      assert alert.breaker =~ host
      assert alert.breaker_log_name == event.meta.breaker
    end
  end

  describe "track_parsing_performance/4" do
    test "emits parser metrics with events_per_second calculation", %{handler_id: handler_id} do
      ref = make_ref()
      parent = self()

      :telemetry.attach(
        handler_id,
        [:tymeslot, :parser, :performance],
        fn _event, measurements, metadata, _config ->
          send(parent, {:telemetry, ref, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Metrics.track_parsing_performance(:ical, 1024, 500.0, 100)

      assert_receive {:telemetry, ^ref, measurements, %{parser: :ical}}
      assert measurements.duration == 500.0
      assert measurements.size == 1024
      assert measurements.event_count == 100
      assert measurements.events_per_second == 200.0
    end
  end

  describe "setup_handlers/0" do
    test "attaches all expected handlers" do
      # Detach any existing handlers first to avoid conflicts
      expected_events = [
        [:tymeslot, :calendar, :list_events],
        [:tymeslot, :calendar, :create_event],
        [:tymeslot, :calendar, :update_event],
        [:tymeslot, :calendar, :delete_event],
        [:tymeslot, :http, :request],
        [:tymeslot, :circuit_breaker, :state_change],
        [:tymeslot, :parser, :performance]
      ]

      Enum.each(expected_events, fn event ->
        try do
          :telemetry.detach("#{inspect(event)}-handler")
        rescue
          _error -> :ok
        end
      end)

      # The handlers are the application's own, attached at boot: leave them
      # attached however this test ends, or every later test runs without
      # them (no breaker-open alert, for one).
      on_exit(fn -> Metrics.setup_handlers() end)

      assert :ok = Metrics.setup_handlers()

      # :telemetry.execute/3 succeeds even with zero handlers attached, so the
      # only meaningful assertion is that each event genuinely carries one.
      Enum.each(expected_events, fn event ->
        assert [%{id: handler_id}] = :telemetry.list_handlers(event)
        assert handler_id == "#{inspect(event)}-handler"
      end)
    end
  end

  describe "the log line of an HTTP request" do
    # Sent through the handler the application attaches at boot, so what is
    # asserted is the line an outbound request leaves behind.
    defp request_log(url, opts \\ []) do
      LogCapture.attach(logger_level: :info)

      Metrics.track_http_request(
        Keyword.get(opts, :method, "get"),
        url,
        Keyword.get(opts, :status, 404),
        Keyword.get(opts, :duration, 100)
      )

      LogCapture.await_log("HTTP request")
    end

    defp request_meta(url, opts \\ []), do: request_log(url, opts).meta

    test "is not written for a success within five seconds" do
      LogCapture.attach(logger_level: :info)
      Metrics.track_http_request("get", "https://example.com", 200, 5_000)

      refute_receive {:captured_log, _}, 100
    end

    test "calls a slow success slow, at info" do
      event = request_log("https://example.com", status: 207, duration: 5_001)

      assert event.level == :info
      assert LogCapture.message_text(event.msg) == "Slow HTTP request"

      assert %{reason: :slow, status_code: 207, duration_ms: 5_001, method: "get"} = event.meta
    end

    for {status, duration} <- [{400, 100}, {404, 100}, {410, 100}, {500, 9_000}] do
      test "warns of a #{status} answer" do
        event =
          request_log("https://example.com", status: unquote(status), duration: unquote(duration))

        assert event.level == :warning
        assert LogCapture.message_text(event.msg) == "HTTP request issue"
        assert %{reason: :error, status_code: unquote(status)} = event.meta
      end
    end

    for duration <- [10, 30_000] do
      test "warns of a request that got no answer after #{duration} ms" do
        event = request_log("https://example.com", status: 0, duration: unquote(duration))

        assert event.level == :warning
        assert LogCapture.message_text(event.msg) == "HTTP request issue"
        assert %{reason: :transport_error, duration_ms: unquote(duration)} = event.meta
      end
    end

    test "carries the host and the redacted path without the query string" do
      meta =
        request_meta(
          "https://www.googleapis.com/calendar/v3/calendars/secret@import.calendar.google.com/events?maxResults=2500&timeMin=2025-06-07T18:15:04Z"
        )

      assert meta.status_code == 404
      assert meta.host == "www.googleapis.com"
      assert meta.path == "/calendar/v3/calendars/:id/events"
      refute Map.has_key?(meta, :url)
    end

    test "carries no path for a slow fetch of a private feed" do
      meta =
        request_meta(
          "https://calendar.example.org/api/calendar/v1/url/#{String.duplicate("aB3-", 21)}ab==/calendar.ics",
          status: 200,
          duration: 5_500
        )

      assert meta.host == Redactor.fingerprint("calendar.example.org")
      assert meta.path == nil
    end

    test "masks a Graph event id with encoded padding" do
      meta =
        request_meta("https://graph.microsoft.com/v1.0/me/events/AAMkAGI2TG93RXhhbXBsZUlkAAA%3D")

      assert meta.path == "/v1.0/me/events/:id"
    end

    test "masks a short CalDAV account and calendar" do
      meta =
        request_meta("https://cloud.example.org/remote.php/dav/calendars/jane/work/",
          method: "REPORT"
        )

      assert meta.path == "/remote.php/dav/calendars/:id/:id/"
    end

    test "masks a Telegram bot token carried in the path" do
      url =
        "https://api.telegram.org/bot123456789:AAHdqTcvCH1vGWJxfSeofSAs0K5PALDsaw/sendMessage"

      assert request_meta(url, method: "post", status: 403).path == "/:id/sendMessage"
    end

    test "keeps an ordinary API path readable on a slow response" do
      meta =
        request_meta("https://api.zoom.us/v2/users/me/meetings", status: 200, duration: 5_001)

      assert meta.path == "/v2/users/me/meetings"
    end
  end

  describe "handle_parser_event/4" do
    test "does not log for fast operations" do
      LogCapture.attach()

      Metrics.handle_parser_event(
        [:tymeslot, :parser, :performance],
        %{duration: 50, size: 100, event_count: 10},
        %{parser: :ical},
        nil
      )

      refute_receive {:captured_log, _}, 100
    end
  end

  describe "sanitize_url (via track_http_request)" do
    test "keeps nothing of a customer's URL but its origin's label", %{handler_id: handler_id} do
      ref = make_ref()
      parent = self()

      :telemetry.attach(
        handler_id,
        [:tymeslot, :http, :request],
        fn _event, _measurements, metadata, _config ->
          send(parent, {:telemetry, ref, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Metrics.track_http_request(
        "GET",
        "https://user:pass@api.example.com/jane?key=k#fragment",
        200,
        100
      )

      assert_receive {:telemetry, ^ref, %{url: url}}
      assert url == "https://#{Redactor.fingerprint("api.example.com")}/:id"
    end

    test "redacts a Telegram bot token carried in the URL path", %{handler_id: handler_id} do
      ref = make_ref()
      parent = self()

      :telemetry.attach(
        handler_id,
        [:tymeslot, :http, :request],
        fn _event, _measurements, metadata, _config ->
          send(parent, {:telemetry, ref, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Metrics.track_http_request(
        "POST",
        "https://api.telegram.org/bot123456789:AAHslQCoMkPBiQdOLLGhTGh-Yr8lS7Kk_i0/sendMessage",
        200,
        100
      )

      assert_receive {:telemetry, ^ref, %{url: url}}
      refute url =~ "AAHslQCoMkPBiQdOLLGhTGh-Yr8lS7Kk_i0"
      refute url =~ "123456789:"
      assert url =~ "api.telegram.org"
    end
  end
end
