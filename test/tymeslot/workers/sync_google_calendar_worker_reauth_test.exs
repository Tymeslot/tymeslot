defmodule Tymeslot.Workers.SyncGoogleCalendarWorkerReauthTest do
  @moduledoc """
  A sync worker that encounters a credential it cannot decrypt, or one Google
  itself rejects, must flag the integration as `needs_reauth` and complete the
  Oban job with `{:discard, _}` — never crash. Once the user reconnects, the
  flag must clear so the sweep-level `needs_reauth` filter doesn't keep the
  integration stranded.
  """
  use Tymeslot.DataCase, async: true

  @moduletag :workers
  @moduletag :calendar
  @moduletag :security

  use Oban.Testing, repo: Tymeslot.Repo

  import Mox

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.HealthCheck.Monitor
  alias Tymeslot.Integrations.Shared.ReauthHandling
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.SyncGoogleCalendarWorker

  describe "perform/1 when stored credentials cannot be decrypted" do
    test "flags the integration for reauth and discards the job without crashing" do
      # A credential encrypted under a key that is genuinely gone (or a corrupt
      # value) verifies under no key in the keyring. Since the data key is now
      # decoupled from SECRET_KEY_BASE, rotating the session secret no longer
      # produces this — so simulate real key loss with undecryptable bytes.
      integration =
        insert(:calendar_integration,
          provider: "google",
          is_active: true,
          access_token_encrypted: :crypto.strong_rand_bytes(40),
          refresh_token_encrypted: :crypto.strong_rand_bytes(40)
        )

      refute integration.needs_reauth

      assert {:discard, reason} =
               perform_job(SyncGoogleCalendarWorker, %{
                 "calendar_integration_id" => integration.id
               })

      assert reason =~ "reauthentication"

      reloaded = Repo.get!(CalendarIntegrationSchema, integration.id)
      assert reloaded.needs_reauth == true
      assert reloaded.sync_error =~ "could not be decrypted"
    end
  end

  describe "perform/1 when Google rejects the stored credentials" do
    setup :verify_on_exit!

    # The scheduled probe reaches the same verdict on its own cadence, but the
    # 15-minute sweep would re-queue this job several more times first, each
    # one refused identically. Flagging removes the integration from the
    # sweep's population on the first refusal instead.
    test "flags for reconnection rather than discarding silently" do
      integration = insert(:calendar_integration, provider: "google", is_active: true)

      refute integration.needs_reauth

      expect(GoogleCalendarAPIMock, :list_events_incremental, fn _integration ->
        {:error, :unauthorized, "Token revoked"}
      end)

      assert {:discard, reason} =
               perform_job(SyncGoogleCalendarWorker, %{
                 "calendar_integration_id" => integration.id
               })

      assert reason =~ "reauthentication"

      reloaded = Repo.get!(CalendarIntegrationSchema, integration.id)
      assert reloaded.needs_reauth == true
      assert reloaded.sync_error =~ "Google rejected the stored credentials"
    end

    # Google refused this deployment's own OAuth app: reconnecting could not
    # work, and counting it would end in calling the calendar unhealthy.
    test "retries a refusal of the OAuth app without flagging or counting it" do
      integration = insert(:calendar_integration, provider: "google", is_active: true)

      expect(GoogleCalendarAPIMock, :list_events_incremental, fn _integration ->
        {:error, :oauth_client_rejected, "Token refresh failed: invalid_client"}
      end)

      assert {:error, :oauth_client_rejected} =
               perform_job(SyncGoogleCalendarWorker, %{
                 "calendar_integration_id" => integration.id
               })

      refute Repo.reload!(integration).needs_reauth

      assert %{consecutive_sync_failures: 0} =
               Monitor.get_state(:calendar, integration.id, integration.user_id)
    end

    # A push notification or a requested sync still reaches a flagged calendar.
    test "keeps the diagnosis of a grant already known to be gone" do
      integration = insert(:calendar_integration, provider: "google", is_active: true)
      :ok = ReauthHandling.flag(:calendar, integration, :expired_grant)

      expect(GoogleCalendarAPIMock, :list_events_incremental, fn _integration ->
        {:error, :unauthorized, "Token revoked"}
      end)

      assert {:discard, _reason} =
               perform_job(SyncGoogleCalendarWorker, %{
                 "calendar_integration_id" => integration.id
               })

      assert %{needs_reauth: true, reauth_cause: :expired_grant, sync_error: message} =
               Repo.get!(CalendarIntegrationSchema, integration.id)

      assert message == ReauthHandling.reauth_error_message(:expired_grant)
    end

    test "stores the untranslated reason whatever locale the job runs under" do
      integration = insert(:calendar_integration, provider: "google", is_active: true)

      expect(GoogleCalendarAPIMock, :list_events_incremental, fn _integration ->
        {:error, :unauthorized, "Token revoked"}
      end)

      Gettext.put_locale(TymeslotWeb.Gettext, "de")

      assert {:discard, _reason} =
               perform_job(SyncGoogleCalendarWorker, %{
                 "calendar_integration_id" => integration.id
               })

      assert Repo.get!(CalendarIntegrationSchema, integration.id).sync_error ==
               "Google rejected the stored credentials. Please reconnect the integration."
    end

    test "flags for reconnection when the bootstrap is the call that is refused" do
      integration =
        insert(:calendar_integration,
          provider: "google",
          is_active: true,
          google_sync_token: nil
        )

      expect(GoogleCalendarAPIMock, :list_events_incremental, fn _integration ->
        {:error, :no_sync_token}
      end)

      expect(GoogleCalendarAPIMock, :bootstrap_sync, fn _integration ->
        {:error, :unauthorized, "Token revoked"}
      end)

      assert {:discard, _reason} =
               perform_job(SyncGoogleCalendarWorker, %{
                 "calendar_integration_id" => integration.id
               })

      assert Repo.get!(CalendarIntegrationSchema, integration.id).needs_reauth == true
    end

    # Quota exhaustion and a Calendar-less account are classified ahead of
    # `:unauthorized` in the API client, so neither should ever reach the
    # reconnection path — a rate-limited account has nothing to reconnect.
    test "leaves a rate-limited integration connected" do
      integration = insert(:calendar_integration, provider: "google", is_active: true)

      expect(GoogleCalendarAPIMock, :list_events_incremental, fn _integration ->
        {:error, :rate_limited, "Quota exceeded"}
      end)

      assert {:error, _reason} =
               perform_job(SyncGoogleCalendarWorker, %{
                 "calendar_integration_id" => integration.id
               })

      assert Repo.get!(CalendarIntegrationSchema, integration.id).needs_reauth == false
    end
  end

  describe "sweep filter" do
    test "list_active_page skips integrations with needs_reauth: true" do
      healthy =
        insert(:calendar_integration,
          provider: "google",
          is_active: true,
          access_token_encrypted: Encryption.encrypt("test-access-token"),
          refresh_token_encrypted: Encryption.encrypt("test-refresh-token")
        )

      flagged =
        insert(:calendar_integration,
          provider: "google",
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
          provider: "google",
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
      # The hourly background token refresh goes through `update/2`. It must not
      # clear a flag raised for an unrelated reason, or a broken integration is
      # handed straight back to the sync sweep every hour.
      integration =
        insert(:calendar_integration,
          provider: "google",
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
          provider: "google",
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
