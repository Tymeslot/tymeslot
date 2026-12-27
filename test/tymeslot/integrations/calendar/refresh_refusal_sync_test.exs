defmodule Tymeslot.Integrations.Calendar.RefreshRefusalSyncTest do
  @moduledoc """
  A calendar sync, or the write of a booking, whose token refresh is refused.
  Only a refusal that names the owner's grant asks them to reconnect; any other
  leaves the calendar connected and fails the job, so the next one tries again.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :integrations
  @moduletag :calendar

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.Google.CalendarAPI, as: GoogleCalendarAPI
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPI, as: OutlookCalendarAPI
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.RefreshOutlookCalendarWorker
  alias Tymeslot.Workers.SyncGoogleCalendarWorker
  alias Tymeslot.Workers.SyncOutlookCalendarWorker

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot,
      google_calendar_api_module: GoogleCalendarAPI,
      google_oauth: [client_id: "client", client_secret: "secret"],
      outlook_calendar_api_module: OutlookCalendarAPI,
      outlook_oauth: [client_id: "client", client_secret: "secret", state_secret: "state"]
    )
  end

  for {worker, provider, args} <- [
        {SyncGoogleCalendarWorker, "google", %{}},
        {SyncOutlookCalendarWorker, "outlook", %{"graph_resource_id" => "event-1"}},
        {RefreshOutlookCalendarWorker, "outlook", %{}}
      ] do
    describe "#{inspect(worker)}" do
      @worker worker
      @provider provider
      @args Macro.escape(args)

      for {name, body} <- [
            {"the request as invalid", ~s({"error":"invalid_request"})},
            {"it without a code", "Bad Request"}
          ] do
        test "leaves the calendar connected when the provider refuses #{name}" do
          integration = expired_integration(@provider)
          refuse_refresh(unquote(body))

          assert {:error, _reason} = sync(@worker, integration, unquote(@args))

          refute Repo.reload!(integration).needs_reauth
          refute_enqueued(worker: EmailWorker)
        end
      end

      test "asks the owner to reconnect when the provider refuses the grant" do
        integration = expired_integration(@provider)
        refuse_refresh(~s({"error":"invalid_grant"}))

        assert {:discard, _reason} = sync(@worker, integration, unquote(@args))

        assert Repo.reload!(integration).needs_reauth

        assert_enqueued(
          worker: EmailWorker,
          args: %{
            "action" => "send_integration_reauth_notification",
            "integration_id" => integration.id
          }
        )
      end
    end
  end

  # Nothing was asked of the calendar, so this is no answer about the booking.
  for provider <- ["google", "outlook"] do
    test "a booking #{provider} would not renew the token for is written by a later attempt" do
      with_scoped_config(:tymeslot, :calendar_module, Operations)
      integration = expired_integration(unquote(provider))

      meeting =
        insert(:meeting,
          organizer_user_id: integration.user_id,
          calendar_integration_id: integration.id
        )

      args = %{"action" => "create", "meeting_id" => meeting.id}

      refuse_refresh(~s({"error":"invalid_request"}))

      assert {:error, :token_refresh_refused} = perform_job(CalendarEventWorker, args)
      refute_enqueued(worker: EmailWorker)

      renew_then_create("event-1")

      assert :ok = perform_job(CalendarEventWorker, args, attempt: 2)
      assert Repo.reload!(meeting).provider_event_id == "event-1"
    end
  end

  defp renew_then_create(event_id) do
    stub(Tymeslot.HTTPClientMock, :request, fn _method, url, _body, _headers, _opts ->
      body =
        if url =~ "token",
          do: %{"access_token" => "new", "refresh_token" => "refresh", "expires_in" => 3600},
          else: %{"id" => event_id}

      {:ok, %Req.Response{status: 200, body: Jason.encode!(body)}}
    end)
  end

  defp expired_integration(provider) do
    insert(:calendar_integration,
      user: insert(:user),
      provider: provider,
      access_token_encrypted: Encryption.encrypt("expired-access"),
      refresh_token_encrypted: Encryption.encrypt("refresh"),
      token_expires_at: DateTime.add(DateTime.utc_now(), -3600),
      google_sync_token: "sync-token",
      graph_delta_link: "https://graph.microsoft.com/v1.0/me/calendarView/delta?$deltatoken=a",
      last_full_sync_at: DateTime.utc_now(:second)
    )
  end

  defp refuse_refresh(body) do
    expect(Tymeslot.HTTPClientMock, :request, fn :post, _url, _body, _headers, _opts ->
      {:ok, %Req.Response{status: 400, body: body}}
    end)
  end

  defp sync(worker, integration, args),
    do: perform_job(worker, Map.put(args, "calendar_integration_id", integration.id))
end
