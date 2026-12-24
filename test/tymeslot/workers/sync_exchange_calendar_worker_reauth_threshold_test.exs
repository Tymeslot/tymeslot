defmodule Tymeslot.Workers.SyncExchangeCalendarWorkerReauthThresholdTest do
  @moduledoc """
  An Exchange server's rejection of the stored login is believed only once it
  has lasted `ReauthHandling.password_rejection_threshold/0` consecutive sync
  cycles, as a CalDAV server's is
  (`SyncCalDavCalendarWorkerReauthThresholdTest`).
  """
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :calendar
  @moduletag :integrations

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.ExchangeSyncStubs
  import Tymeslot.Test.ClockHelpers

  alias Ecto.Changeset
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.ExchangeCase
  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Integrations.Calendar.Runtime.BookingIntegrationResolver
  alias Tymeslot.Integrations.HealthCheck.IntegrationHealthStateQueries
  alias Tymeslot.Integrations.Shared.ProviderBreakers
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.SyncExchangeCalendarWorker

  @base_url "https://threshold.example.com/EWS/Exchange.asmx"

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :caldav_reauth_after_failed_cycles, 3)
    ExchangeCase.reset_breaker(@base_url)

    integration =
      insert(:calendar_integration,
        provider: "exchange",
        base_url: @base_url,
        username_encrypted: Encryption.encrypt("user@example.com"),
        password_encrypted: Encryption.encrypt("secret"),
        provider_account_email: "user@example.com",
        calendar_list: []
      )

    %{integration: integration}
  end

  defp answer_with(status),
    do: ReqTest.stub(:tymeslot_http, fn conn -> Conn.resp(conn, status, "") end)

  # Other requests to the same host failing, not this integration's syncs,
  # which would have ended the run of rejections themselves.
  defp open_breaker do
    host = ProviderBreakers.host_from_base_url(@base_url)

    for _failure <- 1..CalendarCircuitBreaker.get_config(:exchange).failure_threshold do
      CalendarCircuitBreaker.with_breaker(:exchange, [host: host], fn ->
        {:error, :network_error}
      end)
    end

    assert CalendarCircuitBreaker.refusing?(:exchange, host)
  end

  defp rejections(integration) do
    {:ok, row} = IntegrationHealthStateQueries.get(:calendar, integration.id)
    row.consecutive_credential_rejections
  end

  # The next cycle of the 15-minute sweep.
  defp assert_discarded(integration) do
    advance_clock(15 * 60)
    assert {:discard, reason} = run(integration)
    assert SyncExchangeCalendarWorker.expected_outcome?(reason)
  end

  for status <- [401, 403] do
    test "#{status}: the mailbox stays bookable until the third rejected cycle flags it", %{
      integration: integration
    } do
      answer_with(unquote(status))

      assert_discarded(integration)
      assert_discarded(integration)

      waiting = Repo.reload!(integration)
      refute waiting.needs_reauth
      assert waiting.sync_error == nil
      assert rejections(integration) == 2
      assert %{id: _target} = BookingIntegrationResolver.resolve(integration.user_id)
      refute_enqueued(worker: EmailWorker)

      assert_discarded(integration)

      flagged = Repo.reload!(integration)
      assert flagged.needs_reauth
      assert flagged.reauth_cause == :rejected_credentials

      assert flagged.sync_error ==
               "The Exchange server rejected the stored credentials. Please reconnect the integration."

      assert_enqueued(
        worker: EmailWorker,
        args: %{
          "action" => "send_integration_reauth_notification",
          "integration_id" => integration.id
        }
      )
    end
  end

  test "a completed cycle in between restarts the count", %{integration: integration} do
    answer_with(401)
    assert_discarded(integration)
    assert_discarded(integration)

    stub_full_sync()
    assert :ok = run(integration)
    assert rejections(integration) == 0

    answer_with(401)
    assert_discarded(integration)
    assert_discarded(integration)
    refute Repo.reload!(integration).needs_reauth
  end

  test "a cycle that fails another way in between restarts the count", %{
    integration: integration
  } do
    answer_with(401)
    assert_discarded(integration)
    assert_discarded(integration)

    answer_with(503)
    assert_discarded(integration)
    assert rejections(integration) == 0
  end

  test "a cycle the host's open breaker refused leaves the count as it is", %{
    integration: integration
  } do
    answer_with(401)
    assert_discarded(integration)
    assert_discarded(integration)

    open_breaker()
    assert {:snooze, _seconds} = run(integration)
    assert rejections(integration) == 2
  end

  # No server was asked, so no later cycle can answer otherwise.
  test "a missing mailbox address is flagged at once", %{integration: integration} do
    integration =
      integration
      |> Changeset.change(
        username_encrypted: Encryption.encrypt("DOMAIN\\user"),
        provider_account_email: nil
      )
      |> Repo.update!()

    stub_full_sync()
    assert_discarded(integration)
    assert %{needs_reauth: true, reauth_cause: :no_mailbox} = Repo.reload!(integration)
  end
end
