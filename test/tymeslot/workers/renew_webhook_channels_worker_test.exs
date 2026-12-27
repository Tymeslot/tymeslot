defmodule Tymeslot.Workers.RenewWebhookChannelsWorkerTest do
  use Tymeslot.DataCase, async: true

  @moduletag :workers
  @moduletag :calendar

  use Oban.Testing, repo: Tymeslot.Repo
  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.WorkerTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Google.CalendarAPI
  alias Tymeslot.Integrations.Calendar.WriteRefusal
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.RenewWebhookChannelsWorker

  describe "perform/1 - no expiring integrations" do
    test "returns :ok when there are no expiring Google channels or Outlook subscriptions" do
      # No integrations inserted - both lists will be empty
      assert :ok = perform_job(RenewWebhookChannelsWorker, %{})
    end

    test "returns :ok when Google integrations exist but are not expiring soon" do
      # Channel expires far in the future (well beyond the 48h window)
      insert(:calendar_integration,
        provider: "google",
        google_channel_id: "non-expiring-channel",
        google_channel_expires_at: DateTime.add(DateTime.utc_now(), 72, :hour)
      )

      # No jobs should be scheduled
      assert :ok = perform_job(RenewWebhookChannelsWorker, %{})
      refute_enqueued(worker: RenewWebhookChannelsWorker, args: %{"provider" => "google"})
    end
  end

  describe "perform/1 - expiring Google channels" do
    test "enqueues a per-integration renewal job for an expiring Google channel" do
      integration =
        insert(:calendar_integration,
          provider: "google",
          google_channel_id: "expiring-channel",
          google_channel_expires_at: DateTime.add(DateTime.utc_now(), 12, :hour)
        )

      assert :ok = perform_job(RenewWebhookChannelsWorker, %{})

      assert_enqueued(
        worker: RenewWebhookChannelsWorker,
        args: %{"calendar_integration_id" => integration.id, "provider" => "google"}
      )
    end
  end

  describe "perform/1 - integrations awaiting reauthorisation" do
    test "does not renew an expiring Google channel for a flagged integration" do
      # A flagged integration cannot succeed at renewal until its owner
      # reconnects, so re-registering its channel every day only burns retries
      # and raises a daily permanent-failure alert.
      integration =
        insert(:calendar_integration,
          provider: "google",
          google_channel_id: "expiring-channel",
          google_channel_expires_at: DateTime.add(DateTime.utc_now(), 12, :hour),
          needs_reauth: true
        )

      assert :ok = perform_job(RenewWebhookChannelsWorker, %{})

      refute_enqueued(
        worker: RenewWebhookChannelsWorker,
        args: %{"calendar_integration_id" => integration.id}
      )
    end

    test "does not renew an expiring Outlook subscription for a flagged integration" do
      integration =
        insert(:calendar_integration,
          provider: "outlook",
          graph_subscription_id: "expiring-subscription",
          graph_subscription_expires_at: DateTime.add(DateTime.utc_now(), 12, :hour),
          needs_reauth: true
        )

      assert :ok = perform_job(RenewWebhookChannelsWorker, %{})

      refute_enqueued(
        worker: RenewWebhookChannelsWorker,
        args: %{"calendar_integration_id" => integration.id}
      )
    end
  end

  describe "perform/1 - integrations that only refuse bookings" do
    setup do
      with_scoped_config(:tymeslot, :webhook_base_url, "https://tymeslot.example")
    end

    for {provider, channel} <- [
          {"google",
           [google_channel_id: "expiring", google_channel_expires_at: ~U[2026-01-01 00:00:00Z]]},
          {"google", []},
          {"outlook",
           [
             graph_subscription_id: "expiring",
             graph_subscription_expires_at: ~U[2026-01-01 00:00:00Z]
           ]},
          {"outlook", []}
        ] do
      state = if channel == [], do: "missing", else: "expiring"

      test "registers the #{state} channel of a #{provider} one, which goes on syncing" do
        integration =
          insert(
            :calendar_integration,
            [provider: unquote(provider)] ++ unquote(Macro.escape(channel))
          )

        {:ok, _flagged, :new_flag} = WriteRefusal.flag(integration)

        assert :ok = perform_job(RenewWebhookChannelsWorker, %{})

        assert_enqueued(
          worker: RenewWebhookChannelsWorker,
          args: %{
            "calendar_integration_id" => integration.id,
            "provider" => unquote(provider)
          }
        )
      end
    end
  end

  describe "perform/1 - expiring Outlook subscriptions" do
    test "enqueues a per-integration renewal job for an expiring Outlook subscription" do
      integration =
        insert(:calendar_integration,
          provider: "outlook",
          graph_subscription_id: "expiring-subscription",
          graph_subscription_expires_at: DateTime.add(DateTime.utc_now(), 12, :hour)
        )

      assert :ok = perform_job(RenewWebhookChannelsWorker, %{})

      assert_enqueued(
        worker: RenewWebhookChannelsWorker,
        args: %{"calendar_integration_id" => integration.id, "provider" => "outlook"}
      )
    end
  end

  describe "perform/1 - per-integration renewal" do
    setup :verify_on_exit!

    test "renews a Google channel via the API module" do
      integration =
        insert(:calendar_integration,
          provider: "google",
          google_channel_id: "renewal-target",
          google_channel_expires_at: DateTime.add(DateTime.utc_now(), 12, :hour)
        )

      expect(GoogleCalendarAPIMock, :register_push_channel, fn _integration ->
        {:ok, integration}
      end)

      assert :ok =
               perform_job(RenewWebhookChannelsWorker, %{
                 "calendar_integration_id" => integration.id,
                 "provider" => "google"
               })
    end

    test "renews an Outlook subscription via the API module" do
      integration =
        insert(:calendar_integration,
          provider: "outlook",
          graph_subscription_id: "renewal-target",
          graph_subscription_expires_at: DateTime.add(DateTime.utc_now(), 12, :hour)
        )

      expect(OutlookCalendarAPIMock, :register_graph_subscription, fn _integration ->
        {:ok, integration}
      end)

      assert :ok =
               perform_job(RenewWebhookChannelsWorker, %{
                 "calendar_integration_id" => integration.id,
                 "provider" => "outlook"
               })
    end

    # A run the Oban lifeline repeats after the renewal was stored finds the
    # channel no longer due and leaves it alone, rather than opening another.
    test "a rescued Google renewal does not register a second channel" do
      integration =
        insert(:calendar_integration,
          provider: "google",
          google_channel_id: "renewal-target",
          google_channel_expires_at: DateTime.add(DateTime.utc_now(), 12, :hour)
        )

      expect(GoogleCalendarAPIMock, :register_push_channel, 1, fn integration ->
        integration
        |> Changeset.change(
          google_channel_id: "renewed-channel",
          google_channel_expires_at: DateTime.add(DateTime.utc_now(:second), 7, :day)
        )
        |> Repo.update()
      end)

      job =
        persisted_job(RenewWebhookChannelsWorker, %{
          "calendar_integration_id" => integration.id,
          "provider" => "google"
        })

      assert :ok = RenewWebhookChannelsWorker.perform(job)
      assert :ok = RenewWebhookChannelsWorker.perform(job)

      assert Repo.get!(CalendarIntegrationSchema, integration.id).google_channel_id ==
               "renewed-channel"
    end

    test "a rescued Outlook renewal does not renew the subscription again" do
      integration =
        insert(:calendar_integration,
          provider: "outlook",
          graph_subscription_id: "renewal-target",
          graph_subscription_expires_at: DateTime.add(DateTime.utc_now(), 12, :hour)
        )

      expect(OutlookCalendarAPIMock, :register_graph_subscription, 1, fn integration ->
        integration
        |> Changeset.change(
          graph_subscription_expires_at: DateTime.add(DateTime.utc_now(:second), 3, :day)
        )
        |> Repo.update()
      end)

      job =
        persisted_job(RenewWebhookChannelsWorker, %{
          "calendar_integration_id" => integration.id,
          "provider" => "outlook"
        })

      assert :ok = RenewWebhookChannelsWorker.perform(job)
      assert :ok = RenewWebhookChannelsWorker.perform(job)
    end

    test "returns :ok when WEBHOOK_BASE_URL is not configured for Google" do
      integration =
        insert(:calendar_integration,
          provider: "google",
          google_channel_id: "no-url-channel",
          google_channel_expires_at: DateTime.add(DateTime.utc_now(), 12, :hour)
        )

      expect(GoogleCalendarAPIMock, :register_push_channel, fn _integration ->
        {:error, :webhook_base_url_not_configured}
      end)

      assert :ok =
               perform_job(RenewWebhookChannelsWorker, %{
                 "calendar_integration_id" => integration.id,
                 "provider" => "google"
               })
    end

    test "returns :ok when WEBHOOK_BASE_URL is not configured for Outlook" do
      integration =
        insert(:calendar_integration,
          provider: "outlook",
          graph_subscription_id: "no-url-sub",
          graph_subscription_expires_at: DateTime.add(DateTime.utc_now(), 12, :hour)
        )

      expect(OutlookCalendarAPIMock, :register_graph_subscription, fn _integration ->
        {:error, :webhook_base_url_not_configured}
      end)

      assert :ok =
               perform_job(RenewWebhookChannelsWorker, %{
                 "calendar_integration_id" => integration.id,
                 "provider" => "outlook"
               })
    end

    test "surfaces Google provider HTTP errors as {:error, _} so Oban retries" do
      # The provider API has four documented non-retryable responses — 401
      # (token revoked), 403 (forbidden), 500 (server blew up), and any
      # transport failure. The worker collapses them all to `{:error, reason}`
      # so Oban's retry machinery (max_attempts: 3) gets a chance to recover.
      integration =
        insert(:calendar_integration,
          provider: "google",
          google_channel_id: "failing-channel",
          google_channel_expires_at: DateTime.add(DateTime.utc_now(), 12, :hour)
        )

      expect(GoogleCalendarAPIMock, :register_push_channel, fn _integration ->
        {:error, {:http_error, 500}}
      end)

      assert {:error, {:http_error, 500}} =
               perform_job(RenewWebhookChannelsWorker, %{
                 "calendar_integration_id" => integration.id,
                 "provider" => "google"
               })
    end

    test "surfaces Outlook provider HTTP errors as {:error, _} so Oban retries" do
      integration =
        insert(:calendar_integration,
          provider: "outlook",
          graph_subscription_id: "failing-sub",
          graph_subscription_expires_at: DateTime.add(DateTime.utc_now(), 12, :hour)
        )

      expect(OutlookCalendarAPIMock, :register_graph_subscription, fn _integration ->
        {:error, {:http_error, 401}}
      end)

      assert {:error, {:http_error, 401}} =
               perform_job(RenewWebhookChannelsWorker, %{
                 "calendar_integration_id" => integration.id,
                 "provider" => "outlook"
               })
    end

    test "surfaces Google three-element {:error, type, reason} responses so Oban retries" do
      # Transport/network failures surface as a three-element tuple
      # (e.g. `{:error, :network_error, "…"}`). The worker must collapse these
      # to `{:error, reason}` rather than crashing with a CaseClauseError.
      integration =
        insert(:calendar_integration,
          provider: "google",
          google_channel_id: "network-failing-channel",
          google_channel_expires_at: DateTime.add(DateTime.utc_now(), 12, :hour)
        )

      expect(GoogleCalendarAPIMock, :register_push_channel, fn _integration ->
        {:error, :network_error, "HTTP 503 (see logs for details)"}
      end)

      assert {:error, "HTTP 503 (see logs for details)"} =
               perform_job(RenewWebhookChannelsWorker, %{
                 "calendar_integration_id" => integration.id,
                 "provider" => "google"
               })
    end

    test "surfaces Outlook three-element {:error, type, reason} responses so Oban retries" do
      integration =
        insert(:calendar_integration,
          provider: "outlook",
          graph_subscription_id: "network-failing-sub",
          graph_subscription_expires_at: DateTime.add(DateTime.utc_now(), 12, :hour)
        )

      expect(OutlookCalendarAPIMock, :register_graph_subscription, fn _integration ->
        {:error, :network_error, "HTTP 503 (see logs for details)"}
      end)

      assert {:error, "HTTP 503 (see logs for details)"} =
               perform_job(RenewWebhookChannelsWorker, %{
                 "calendar_integration_id" => integration.id,
                 "provider" => "outlook"
               })
    end

    test "discards and flags for reconnection when the Google calendar is gone" do
      # The channel endpoint is calendar-scoped, so a 404 means the booking
      # calendar was deleted at the provider. Retrying cannot recover it, and
      # exhausting the retries raises a permanent-failure admin alert daily.
      integration =
        insert(:calendar_integration,
          provider: "google",
          google_channel_id: "orphaned-channel",
          google_channel_expires_at: DateTime.add(DateTime.utc_now(), 12, :hour),
          needs_reauth: false
        )

      expect(GoogleCalendarAPIMock, :register_push_channel, fn _integration ->
        {:error, :not_found, "Calendar not found"}
      end)

      assert {:discard, "Booking calendar not found — user action required"} =
               perform_job(RenewWebhookChannelsWorker, %{
                 "calendar_integration_id" => integration.id,
                 "provider" => "google"
               })

      reloaded = Repo.get!(CalendarIntegrationSchema, integration.id)
      assert reloaded.needs_reauth
      assert reloaded.sync_error =~ "no longer exists"
    end

    test "discards and flags for reconnection when the Outlook calendar is gone" do
      integration =
        insert(:calendar_integration,
          provider: "outlook",
          graph_subscription_id: "orphaned-sub",
          graph_subscription_expires_at: DateTime.add(DateTime.utc_now(), 12, :hour),
          needs_reauth: false
        )

      expect(OutlookCalendarAPIMock, :register_graph_subscription, fn _integration ->
        {:error, :not_found, "Calendar not found"}
      end)

      assert {:discard, "Booking calendar not found — user action required"} =
               perform_job(RenewWebhookChannelsWorker, %{
                 "calendar_integration_id" => integration.id,
                 "provider" => "outlook"
               })

      reloaded = Repo.get!(CalendarIntegrationSchema, integration.id)
      assert reloaded.needs_reauth
      assert reloaded.sync_error =~ "no longer exists"
    end
  end

  describe "perform/1 - refused credentials" do
    test "discards and flags for reconnection when Microsoft refuses the credentials" do
      integration =
        insert(:calendar_integration,
          provider: "outlook",
          graph_subscription_id: "revoked-sub",
          graph_subscription_expires_at: DateTime.add(DateTime.utc_now(), 12, :hour),
          needs_reauth: false
        )

      expect(OutlookCalendarAPIMock, :register_graph_subscription, fn _integration ->
        {:error, :unauthorized, "Token refresh failed: invalid_grant"}
      end)

      assert {:discard, reason} =
               perform_job(RenewWebhookChannelsWorker, %{
                 "calendar_integration_id" => integration.id,
                 "provider" => "outlook"
               })

      assert RenewWebhookChannelsWorker.expected_outcome?(reason)

      reloaded = Repo.get!(CalendarIntegrationSchema, integration.id)
      assert reloaded.needs_reauth

      assert reloaded.sync_error ==
               "Microsoft rejected the stored credentials. Please reconnect the integration."
    end

    test "retries without flagging when Microsoft refuses the OAuth app" do
      integration =
        insert(:calendar_integration,
          provider: "outlook",
          graph_subscription_id: "expiring-sub",
          graph_subscription_expires_at: DateTime.add(DateTime.utc_now(), 12, :hour),
          needs_reauth: false
        )

      expect(OutlookCalendarAPIMock, :register_graph_subscription, fn _integration ->
        {:error, :oauth_client_rejected, "Token refresh failed: invalid_client"}
      end)

      assert {:error, :oauth_client_rejected} =
               perform_job(RenewWebhookChannelsWorker, %{
                 "calendar_integration_id" => integration.id,
                 "provider" => "outlook"
               })

      refute Repo.reload!(integration).needs_reauth
    end

    # Google answers 401 for an unverified webhook domain too, which no owner
    # can fix by reconnecting.
    test "retries without flagging when Google answers unauthorised" do
      integration =
        insert(:calendar_integration,
          provider: "google",
          google_channel_id: "refused-channel",
          google_channel_expires_at: DateTime.add(DateTime.utc_now(), 12, :hour),
          needs_reauth: false
        )

      expect(GoogleCalendarAPIMock, :register_push_channel, fn _integration ->
        {:error, :unauthorized, "Token expired or invalid"}
      end)

      assert {:error, "Token expired or invalid"} =
               perform_job(RenewWebhookChannelsWorker, %{
                 "calendar_integration_id" => integration.id,
                 "provider" => "google"
               })

      refute Repo.get!(CalendarIntegrationSchema, integration.id).needs_reauth
    end
  end

  # The renewal run end to end through the real Google client, with only the
  # HTTP boundary stubbed: Google cannot extend a channel, so each renewal
  # opens a new one and must stop the one it replaces.
  describe "perform/1 - Google renewal through the real client" do
    setup :verify_on_exit!

    setup do
      with_scoped_config(:tymeslot, :webhook_base_url, "https://tymeslot.example")

      stub(GoogleCalendarAPIMock, :register_push_channel, &CalendarAPI.register_push_channel/1)

      integration =
        insert(:calendar_integration,
          provider: "google",
          default_booking_calendar_id: "primary",
          access_token_encrypted: Encryption.encrypt("valid_token"),
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600),
          google_channel_id: "expiring-channel",
          google_channel_resource_id: "expiring-resource",
          google_channel_expires_at: DateTime.add(DateTime.utc_now(), 12, :hour)
        )

      %{integration: integration}
    end

    @watch_url "https://www.googleapis.com/calendar/v3/calendars/primary/events/watch"
    @stop_url "https://www.googleapis.com/calendar/v3/channels/stop"

    defp watch_response do
      {:ok,
       %Req.Response{
         status: 200,
         body: Jason.encode!(%{"id" => "ignored", "resourceId" => "renewed-resource"})
       }}
    end

    test "stops the replaced channel after storing the new one", %{integration: integration} do
      test_pid = self()

      expect(Tymeslot.HTTPClientMock, :request, 2, fn
        :post, @watch_url, _body, _headers, _opts ->
          watch_response()

        :post, @stop_url, body, _headers, _opts ->
          stored = Repo.get!(CalendarIntegrationSchema, integration.id)
          send(test_pid, {:stopped, Jason.decode!(body), stored.google_channel_resource_id})
          {:ok, %Req.Response{status: 204, body: ""}}
      end)

      assert :ok =
               perform_job(RenewWebhookChannelsWorker, %{
                 "calendar_integration_id" => integration.id,
                 "provider" => "google"
               })

      assert_receive {:stopped, stop_body, "renewed-resource"}
      assert stop_body == %{"id" => "expiring-channel", "resourceId" => "expiring-resource"}
    end

    test "renews even when stopping the replaced channel fails", %{integration: integration} do
      expect(Tymeslot.HTTPClientMock, :request, 2, fn
        :post, @watch_url, _body, _headers, _opts ->
          watch_response()

        :post, @stop_url, _body, _headers, _opts ->
          {:error, %Req.TransportError{reason: :timeout}}
      end)

      assert :ok =
               perform_job(RenewWebhookChannelsWorker, %{
                 "calendar_integration_id" => integration.id,
                 "provider" => "google"
               })

      reloaded = Repo.get!(CalendarIntegrationSchema, integration.id)
      assert reloaded.google_channel_resource_id == "renewed-resource"
      refute reloaded.google_channel_id == "expiring-channel"
    end
  end

  describe "perform/1 - push registration backfill (WEBHOOK_BASE_URL set)" do
    setup do
      with_scoped_config(:tymeslot, :webhook_base_url, "https://tymeslot.example")
      :ok
    end

    test "schedules registration for a Google integration that has no channel yet" do
      integration = insert(:calendar_integration, provider: "google", google_channel_id: nil)

      assert :ok = perform_job(RenewWebhookChannelsWorker, %{})

      assert_enqueued(
        worker: RenewWebhookChannelsWorker,
        args: %{"calendar_integration_id" => integration.id, "provider" => "google"}
      )
    end

    test "schedules registration for an Outlook integration that has no subscription yet" do
      integration =
        insert(:calendar_integration, provider: "outlook", graph_subscription_id: nil)

      assert :ok = perform_job(RenewWebhookChannelsWorker, %{})

      assert_enqueued(
        worker: RenewWebhookChannelsWorker,
        args: %{"calendar_integration_id" => integration.id, "provider" => "outlook"}
      )
    end

    test "skips integrations awaiting reauthorisation" do
      integration =
        insert(:calendar_integration,
          provider: "google",
          google_channel_id: nil,
          needs_reauth: true
        )

      assert :ok = perform_job(RenewWebhookChannelsWorker, %{})

      refute_enqueued(
        worker: RenewWebhookChannelsWorker,
        args: %{"calendar_integration_id" => integration.id}
      )
    end

    test "skips inactive integrations" do
      integration =
        insert(:calendar_integration,
          provider: "google",
          google_channel_id: nil,
          is_active: false
        )

      assert :ok = perform_job(RenewWebhookChannelsWorker, %{})

      refute_enqueued(
        worker: RenewWebhookChannelsWorker,
        args: %{"calendar_integration_id" => integration.id}
      )
    end
  end

  describe "perform/1 - push registration backfill (WEBHOOK_BASE_URL unset)" do
    setup do
      without_scoped_config(:tymeslot, :webhook_base_url)
      :ok
    end

    test "does not backfill channel-less integrations when push is disabled" do
      google = insert(:calendar_integration, provider: "google", google_channel_id: nil)
      outlook = insert(:calendar_integration, provider: "outlook", graph_subscription_id: nil)

      assert :ok = perform_job(RenewWebhookChannelsWorker, %{})

      refute_enqueued(
        worker: RenewWebhookChannelsWorker,
        args: %{"calendar_integration_id" => google.id}
      )

      refute_enqueued(
        worker: RenewWebhookChannelsWorker,
        args: %{"calendar_integration_id" => outlook.id}
      )
    end
  end
end
