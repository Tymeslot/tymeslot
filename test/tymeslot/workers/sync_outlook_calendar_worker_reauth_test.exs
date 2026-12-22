defmodule Tymeslot.Workers.SyncOutlookCalendarWorkerReauthTest do
  @moduledoc """
  A sync worker that encounters a credential it cannot decrypt, or one
  Microsoft Graph itself rejects, must flag the integration as `needs_reauth`
  and complete the Oban job with `{:discard, _}` — never crash. Once the user reconnects, the flag must clear so the
  sweep-level `needs_reauth` filter doesn't keep the integration stranded.
  """
  use Tymeslot.DataCase, async: false

  @moduletag :workers
  @moduletag :calendar
  @moduletag :security
  @moduletag sync: :mox_global

  use Oban.Testing, repo: Tymeslot.Repo

  import Mox

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Workers.SyncOutlookCalendarWorker

  describe "perform/1 when stored credentials cannot be decrypted" do
    test "flags the integration for reauth and discards the job without crashing" do
      # A credential encrypted under a key that is genuinely gone (or a corrupt
      # value) verifies under no key in the keyring. Since the data key is now
      # decoupled from SECRET_KEY_BASE, rotating the session secret no longer
      # produces this — so simulate real key loss with undecryptable bytes.
      integration =
        insert(:calendar_integration,
          provider: "outlook",
          is_active: true,
          access_token_encrypted: :crypto.strong_rand_bytes(40),
          refresh_token_encrypted: :crypto.strong_rand_bytes(40)
        )

      refute integration.needs_reauth

      assert {:discard, reason} =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "graph_resource_id" => "AAMkADExampleResourceId00001"
               })

      assert reason =~ "reauthentication"

      reloaded = Repo.get!(CalendarIntegrationSchema, integration.id)
      assert reloaded.needs_reauth == true
      assert reloaded.sync_error =~ "could not be decrypted"
    end
  end

  describe "perform/1 when Graph rejects the stored credentials" do
    setup :set_mox_global
    setup :verify_on_exit!

    # The event id embeds the mailbox's own, and job metadata reaches every line
    # the job writes, Oban's included.
    test "logs the integration, never the event's Graph id" do
      integration =
        insert(:calendar_integration,
          provider: "outlook",
          is_active: true,
          access_token_encrypted: Encryption.encrypt("test-access-token"),
          refresh_token_encrypted: Encryption.encrypt("test-refresh-token"),
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        )

      stub(Tymeslot.HTTPClientMock, :request, fn _method, _url, _body, _headers, _opts ->
        {:ok, %{status: 401, body: ~s({"error":"unauthorized"})}}
      end)

      LogCapture.attach(scope: :test)

      assert {:discard, _reason} =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "graph_resource_id" => "AAMkADExampleResourceId00004"
               })

      event = LogCapture.await_log("Outlook Calendar sync unauthorised")
      assert event.meta.calendar_integration_id == integration.id

      logged = Enum.map_join([event | LogCapture.drain()], "\n", &LogCapture.dump/1)
      refute logged =~ "AAMkADExampleResourceId00004"
      refute Keyword.has_key?(Logger.metadata(), :graph_resource_id)
    end

    # A 401 here is not about this one event: the refresh has already been
    # tried, so every other event notification for this integration is about
    # to be refused the same way, and the sweep would keep re-queueing them.
    test "stores the untranslated reason whatever locale the job runs under" do
      integration =
        insert(:calendar_integration,
          provider: "outlook",
          is_active: true,
          access_token_encrypted: Encryption.encrypt("test-access-token"),
          refresh_token_encrypted: Encryption.encrypt("test-refresh-token"),
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        )

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok, %{status: 401, body: ~s({"error":"unauthorized"})}}
      end)

      Gettext.put_locale(TymeslotWeb.Gettext, "de")

      assert {:discard, _reason} =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "graph_resource_id" => "AAMkADExampleResourceId00002"
               })

      assert Repo.get!(CalendarIntegrationSchema, integration.id).sync_error ==
               "Microsoft rejected the stored credentials. Please reconnect the integration."

      CalendarCircuitBreaker.reset(:outlook)
    end

    test "flags for reconnection rather than discarding silently" do
      integration =
        insert(:calendar_integration,
          provider: "outlook",
          is_active: true,
          access_token_encrypted: Encryption.encrypt("test-access-token"),
          refresh_token_encrypted: Encryption.encrypt("test-refresh-token"),
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        )

      refute integration.needs_reauth

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok, %{status: 401, body: ~s({"error":"unauthorized"})}}
      end)

      assert {:discard, reason} =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "graph_resource_id" => "AAMkADExampleResourceId00002"
               })

      assert reason =~ "reauthentication"

      reloaded = Repo.get!(CalendarIntegrationSchema, integration.id)
      assert reloaded.needs_reauth == true
      assert reloaded.sync_error =~ "Microsoft rejected the stored credentials"

      CalendarCircuitBreaker.reset(:outlook)
    end

    # Throttling is not a credential problem, and a reconnection prompt would
    # send the owner to fix something that is not broken.
    test "leaves a throttled integration connected" do
      integration =
        insert(:calendar_integration,
          provider: "outlook",
          is_active: true,
          access_token_encrypted: Encryption.encrypt("test-access-token"),
          refresh_token_encrypted: Encryption.encrypt("test-refresh-token"),
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        )

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok, %{status: 429, body: ""}}
      end)

      assert {:snooze, _seconds} =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "graph_resource_id" => "AAMkADExampleResourceId00003"
               })

      assert Repo.get!(CalendarIntegrationSchema, integration.id).needs_reauth == false

      CalendarCircuitBreaker.reset(:outlook)
    end
  end

  describe "sweep filter" do
    test "list_active_page skips integrations with needs_reauth: true" do
      healthy =
        insert(:calendar_integration,
          provider: "outlook",
          is_active: true,
          access_token_encrypted: Encryption.encrypt("test-access-token"),
          refresh_token_encrypted: Encryption.encrypt("test-refresh-token")
        )

      flagged =
        insert(:calendar_integration,
          provider: "outlook",
          is_active: true,
          access_token_encrypted: Encryption.encrypt("test-access-token"),
          refresh_token_encrypted: Encryption.encrypt("test-refresh-token"),
          needs_reauth: true
        )

      ids =
        Enum.map(CalendarIntegrationQueries.list_active_page(0, 100), & &1.id)

      assert healthy.id in ids
      refute flagged.id in ids
    end
  end

  describe "clearing needs_reauth on reconnect" do
    test "update_credentials/2 clears the flag" do
      integration =
        insert(:calendar_integration,
          provider: "outlook",
          is_active: true,
          access_token_encrypted: Encryption.encrypt("test-access-token"),
          refresh_token_encrypted: Encryption.encrypt("test-refresh-token"),
          needs_reauth: true
        )

      {:ok, reconnected} =
        CalendarIntegrationQueries.update_credentials(integration, %{
          access_token: "new-access-token",
          refresh_token: "new-refresh-token"
        })

      refute reconnected.needs_reauth
    end

    test "update/2 leaves the flag intact even when it writes tokens" do
      integration =
        insert(:calendar_integration,
          provider: "outlook",
          is_active: true,
          access_token_encrypted: Encryption.encrypt("test-access-token"),
          refresh_token_encrypted: Encryption.encrypt("test-refresh-token"),
          needs_reauth: true
        )

      {:ok, refreshed} =
        CalendarIntegrationQueries.update(integration, %{
          access_token: "new-access-token",
          refresh_token: "new-refresh-token"
        })

      assert refreshed.needs_reauth
    end

    test "update/2 without credential changes leaves the flag intact" do
      integration =
        insert(:calendar_integration,
          provider: "outlook",
          is_active: true,
          access_token_encrypted: Encryption.encrypt("test-access-token"),
          refresh_token_encrypted: Encryption.encrypt("test-refresh-token"),
          needs_reauth: true
        )

      {:ok, renamed} =
        CalendarIntegrationQueries.update(integration, %{name: "Renamed only"})

      assert renamed.needs_reauth
    end
  end
end
