defmodule Tymeslot.Integrations.Calendar.CalDAV.TierDetectorTest do
  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :integrations
  @moduletag :capture_log

  import Tymeslot.ConfigTestHelpers

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Integrations.Calendar.CalDAV.Sync
  alias Tymeslot.Integrations.Calendar.CalDAV.TierDetector
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Security.Encryption

  @path "/calendars/alice/default/"
  @empty_multistatus ~s(<?xml version="1.0"?><multistatus xmlns="DAV:"></multistatus>)

  describe "xml_contains_sync_token?/1" do
    test "returns true when body contains 'sync-token'" do
      assert TierDetector.xml_contains_sync_token?(
               "<d:sync-token>http://example.com/1</d:sync-token>"
             )
    end

    test "returns true when body contains 'sync-collection'" do
      assert TierDetector.xml_contains_sync_token?(
               "<d:supported-report-set><d:sync-collection/></d:supported-report-set>"
             )
    end

    test "returns false when body contains neither sync keyword" do
      refute TierDetector.xml_contains_sync_token?("<d:multistatus><d:response/></d:multistatus>")
    end

    test "returns false for non-binary input" do
      refute TierDetector.xml_contains_sync_token?(nil)
      refute TierDetector.xml_contains_sync_token?(42)
      refute TierDetector.xml_contains_sync_token?([])
    end
  end

  describe "xml_contains_ctag?/1" do
    test "returns true when body contains 'getctag'" do
      assert TierDetector.xml_contains_ctag?("<cs:getctag>abc123</cs:getctag>")
    end

    test "returns false when body does not contain 'getctag'" do
      refute TierDetector.xml_contains_ctag?("<d:multistatus><d:response/></d:multistatus>")
    end

    test "returns false for non-binary input" do
      refute TierDetector.xml_contains_ctag?(nil)
      refute TierDetector.xml_contains_ctag?(42)
    end
  end

  describe "the first sync of a calendar, when a tier probe" do
    setup do
      with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
      with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})

      inserted =
        insert(:calendar_integration,
          provider: "caldav",
          base_url: "http://localhost:65432",
          username_encrypted: Encryption.encrypt("alice"),
          password_encrypted: Encryption.encrypt("s3cret"),
          calendar_paths: [@path],
          is_active: true,
          caldav_sync_tier: nil
        )

      {:ok, integration} = CalendarIntegrationQueries.get(inserted.id)
      %{integration: integration}
    end

    for probe <- [:sync_token, :ctag], failure <- [:timeout, 429, 503] do
      test "for #{probe} meets a #{failure}, fetches in full and stores no tier",
           %{integration: integration} do
        stub_probe(unquote(probe), unquote(failure))

        assert {:ok, _reads} = Sync.run(integration, false)

        assert_received :fetched_events
        assert stored_tier(integration) == nil
      end
    end

    for probe <- [:sync_token, :ctag], status <- [404, 405, 500, 501] do
      test "for #{probe} is answered with a #{status}, stores the full-fetch tier",
           %{integration: integration} do
        stub_probe(unquote(probe), unquote(status))

        assert {:ok, _reads} = Sync.run(integration, false)

        assert_received :fetched_events
        assert stored_tier(integration) == 3
      end
    end
  end

  # Fails the named probe and answers everything else with an empty
  # multistatus, which names neither extension.
  defp stub_probe(probe, failure) do
    test_pid = self()

    ReqTest.stub(:tymeslot_http, fn conn ->
      {:ok, body, conn} = Conn.read_body(conn)

      cond do
        conn.method == "PROPFIND" and body =~ probe_property(probe) ->
          fail(conn, failure)

        conn.method == "REPORT" ->
          send(test_pid, :fetched_events)
          respond(conn)

        true ->
          respond(conn)
      end
    end)
  end

  defp probe_property(:sync_token), do: "sync-token"
  defp probe_property(:ctag), do: "getctag"

  defp fail(conn, :timeout), do: ReqTest.transport_error(conn, :timeout)
  defp fail(conn, status), do: Conn.send_resp(conn, status, "")

  defp respond(conn) do
    conn
    |> Conn.put_resp_content_type("application/xml")
    |> Conn.send_resp(207, @empty_multistatus)
  end

  defp stored_tier(integration) do
    {:ok, reloaded} = CalendarIntegrationQueries.get(integration.id)
    reloaded.caldav_sync_tier
  end
end
