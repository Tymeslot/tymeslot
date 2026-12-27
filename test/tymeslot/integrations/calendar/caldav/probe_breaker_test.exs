defmodule Tymeslot.Integrations.Calendar.CalDAV.ProbeBreakerTest do
  @moduledoc """
  The small requests a sync and a scheduled health check start with (sync
  token, CTag, connectivity) run through the breaker of the server's host, so
  a server that stopped answering is noticed by them and spared them.
  """
  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :integrations
  @moduletag :capture_log

  import Tymeslot.ConfigTestHelpers

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Integrations.Calendar.CalDAV.Breaker
  alias Tymeslot.Integrations.Calendar.CalDAV.Sync
  alias Tymeslot.Integrations.Calendar.CalDAV.SyncCollectionReport
  alias Tymeslot.Integrations.Calendar.CalDAV.TierDetector
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Integrations.HealthCheck
  alias Tymeslot.Integrations.HealthCheck.Monitor
  alias Tymeslot.Security.Encryption

  @host "localhost"
  @base_url "http://localhost:65432"
  @path "/calendars/alice/default/"
  @url @base_url <> @path
  @client %{
    provider: :caldav,
    base_url: @base_url,
    username: "alice",
    password: "s3cret",
    calendar_paths: [@path]
  }

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})
    :ok
  end

  describe "a server that does not answer" do
    setup do
      stub_server(&ReqTest.transport_error(&1, :timeout))
    end

    for probe <- [:fetch_ctag, :fetch_sync_token] do
      test "opens its breaker after three #{probe} probes, and is asked no more" do
        for _attempt <- 1..3 do
          assert {:error, _reason} = apply(SyncCollectionReport, unquote(probe), [@url, @client])
        end

        assert %{status: :open} = CalendarCircuitBreaker.status(:caldav, @host)
        assert requests() != []

        assert {:error, :circuit_open} =
                 apply(SyncCollectionReport, unquote(probe), [@url, @client])

        assert requests() == []
      end
    end

    test "opens its breaker after three sync-collection REPORTs" do
      for _attempt <- 1..3 do
        assert {:error, _reason} = SyncCollectionReport.fetch(@client, @url, "token-1")
      end

      assert %{status: :open} = CalendarCircuitBreaker.status(:caldav, @host)
    end

    test "opens its breaker after three scheduled health checks" do
      for _attempt <- 1..3, do: check(integration())

      assert %{status: :open} = CalendarCircuitBreaker.status(:caldav, @host)
    end
  end

  # Such a server advertises the report and cannot serve it, while its other
  # requests work; the sync drops the report for it.
  test "a server that answers 500 to the sync-collection REPORT keeps its breaker closed" do
    stub_server(&Conn.send_resp(&1, 500, "Internal Server Error"))

    for _attempt <- 1..4 do
      assert {:error, :server_error} = SyncCollectionReport.fetch(@client, @url, "token-1")
    end

    assert %{status: :closed, failure_count: 0} = CalendarCircuitBreaker.status(:caldav, @host)
  end

  describe "while the breaker is open" do
    setup do
      stub_server(&Conn.send_resp(&1, 207, "<multistatus xmlns=\"DAV:\"/>"))
      open_breaker(@client)
    end

    for {tier, tokens} <- [{1, %{@path => "token-1"}}, {1, %{}}, {2, %{}}] do
      test "a tier #{tier} sync with #{map_size(tokens)} stored tokens ends without a request" do
        integration =
          integration(
            caldav_sync_tier: unquote(tier),
            caldav_sync_tokens: unquote(Macro.escape(tokens))
          )

        assert {{:error, :circuit_open}, _reads} = Sync.run(integration, false)
        assert requests() == []

        {:ok, after_sync} = CalendarIntegrationQueries.get(integration.id)
        assert after_sync.caldav_sync_tier == unquote(tier)
      end
    end

    test "a sync that has yet to learn the server's tier does not guess one" do
      integration = integration(caldav_sync_tier: nil)

      assert {{:error, :circuit_open}, _reads} = Sync.run(integration, false)
      assert requests() == []

      {:ok, after_sync} = CalendarIntegrationQueries.get(integration.id)
      assert after_sync.caldav_sync_tier == nil
    end

    # Nothing was sent, so nothing was learnt about this integration.
    for provider <- ["caldav", "radicale"] do
      test "a scheduled health check of a #{provider} calendar is skipped, not failed" do
        client = %{@client | provider: String.to_existing_atom(unquote(provider))}
        open_breaker(client)
        integration = integration(provider: unquote(provider))

        check(integration)

        assert requests() == []

        assert %{status: :healthy, failures: 0, last_error_class: nil} =
                 Monitor.get_state(:calendar, integration.id, integration.user_id)
      end
    end
  end

  test "tier detection opens the breaker of a server that does not answer" do
    stub_server(&ReqTest.transport_error(&1, :timeout))
    integration = integration(caldav_sync_tier: nil)

    for _attempt <- 1..3, do: TierDetector.detect(integration, @client)

    assert %{status: :open} = CalendarCircuitBreaker.status(:caldav, @host)
    assert {:error, :circuit_open} = TierDetector.detect(integration, @client)

    assert {:error, :circuit_open} =
             TierDetector.detect_without_sync_collection(integration, @client)
  end

  # The REPORT was let through, and the breaker opened before the CTag probe
  # that picks the tier to fall back to.
  test "a sync whose fallback probe the breaker refuses keeps its tier" do
    stub_server(fn conn ->
      open_breaker(@client)
      Conn.send_resp(conn, 500, "Internal Server Error")
    end)

    integration = integration(caldav_sync_tier: 1, caldav_sync_tokens: %{@path => "token-1"})

    assert {{:error, :circuit_open}, _reads} = Sync.run(integration, false)
    assert requests() == ["REPORT"]

    {:ok, after_sync} = CalendarIntegrationQueries.get(integration.id)
    assert after_sync.caldav_sync_tier == 1
  end

  describe "one breaker for a server many accounts share" do
    test "mailbox.org has the same one connected as itself and as generic CalDAV" do
      url = "https://dav.mailbox.org"
      generic = %{@client | base_url: url}

      assert CalendarCircuitBreaker.breaker_key(:caldav, url) ==
               CalendarCircuitBreaker.breaker_key(:mailbox_org, url)

      open_breaker(generic)

      assert {:error, :circuit_open} =
               Breaker.run(%{generic | provider: :mailbox_org}, [], fn -> :ok end)
    end

    test "a server whose name only ends alike is not taken for it" do
      refute CalendarCircuitBreaker.shared_host?("notmailbox.org")
      assert CalendarCircuitBreaker.shared_host?("DAV.mailbox.org")

      assert {:caldav, "notmailbox.org"} =
               CalendarCircuitBreaker.client_key(:caldav, "https://notmailbox.org")
    end
  end

  defp check(integration),
    do: HealthCheck.perform_single_check(:calendar, integration.id)

  defp integration(attrs \\ []) do
    inserted =
      insert(
        :calendar_integration,
        Keyword.merge(
          [
            provider: "caldav",
            base_url: @base_url,
            username_encrypted: Encryption.encrypt("alice"),
            password_encrypted: Encryption.encrypt("s3cret"),
            calendar_paths: [@path],
            is_active: true
          ],
          attrs
        )
      )

    {:ok, integration} = CalendarIntegrationQueries.get(inserted.id)
    integration
  end

  defp open_breaker(client) do
    for _attempt <- 1..3, do: Breaker.run(client, [], fn -> {:provider_error, :unreachable} end)
    :ok
  end

  defp stub_server(answer) do
    test_pid = self()

    ReqTest.stub(:tymeslot_http, fn conn ->
      send(test_pid, {:request, conn.method})
      answer.(conn)
    end)

    :ok
  end

  defp requests do
    receive do
      {:request, method} -> [method | requests()]
    after
      0 -> []
    end
  end
end
