defmodule Tymeslot.Integrations.OAuthClientRejectedTest do
  @moduledoc """
  The journey of an expired Microsoft client secret: every calendar and Teams
  refresh is refused until the operator replaces it. No host may be asked to
  reconnect, which could not work, and everything must resume by itself once
  the secret is replaced.
  """

  # async: false: ErrorTracker's `enabled` switch and the telemetry handler
  # that records job outcomes are global, and the sync reaches the HTTP mock
  # through the circuit breaker's process.
  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :integrations
  @moduletag :integration
  @moduletag sync: [:app_env, :mox_global]

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.MeetingTestHelpers

  alias ErrorTracker.Error
  alias Tymeslot.CalendarMock
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Infrastructure.ErrorTracking.ObanOutcomes
  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPI
  alias Tymeslot.Integrations.Calendar.TokenRefreshJob
  alias Tymeslot.Integrations.HealthCheck
  alias Tymeslot.Integrations.HealthCheck.Monitor
  alias Tymeslot.Integrations.Video.CircuitBreaker, as: VideoCircuitBreaker
  alias Tymeslot.Integrations.Video.Teams.TeamsOAuthHelper
  alias Tymeslot.Jobs
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.RefreshOutlookCalendarWorker
  alias Tymeslot.Workers.SyncOutlookCalendarWorker
  alias Tymeslot.Workers.VideoRoomWorker

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    with_config(:error_tracker, enabled: true)
    ObanOutcomes.attach(&Jobs.workers_by_id/1)
    on_exit(&ObanOutcomes.detach/0)

    with_config(:tymeslot,
      outlook_oauth: [client_id: "client", client_secret: "secret", state_secret: "state"],
      outlook_calendar_api_module: CalendarAPI,
      teams_oauth_helper: TeamsOAuthHelper
    )

    stub(CalendarMock, :get_booking_integration_info, fn _meeting -> {:error, :no_integration} end)

    secret = start_supervised!({Agent, fn -> :expired end})

    stub(HTTPClientMock, :request, fn method, url, _body, _headers, _opts ->
      answer(method, URI.parse(url), Agent.get(secret, & &1))
    end)

    %{user: user} = create_user_with_profile()

    expired = [
      user: user,
      access_token_encrypted: Encryption.encrypt("expired-access"),
      refresh_token_encrypted: Encryption.encrypt("valid-refresh"),
      token_expires_at: DateTime.add(DateTime.utc_now(), -3600, :second)
    ]

    calendar =
      insert(
        :calendar_integration,
        [provider: "outlook", graph_delta_link: delta_link()] ++ expired
      )

    teams =
      insert(
        :video_integration,
        [
          provider: "teams",
          base_url: nil,
          api_key_encrypted: nil,
          oauth_scope: "https://graph.microsoft.com/Calendars.ReadWrite offline_access"
        ] ++ expired
      )

    meeting = insert_meeting_for_user(user, %{video_integration_id: teams.id, video_room_id: nil})

    %{secret: secret, calendar: calendar, teams: teams, meeting: meeting}
  end

  defp delta_link, do: "https://graph.microsoft.com/v1.0/me/calendarView/delta?$deltatoken=old"

  defp answer(:post, %{host: "login.microsoftonline.com"}, :expired) do
    {:ok,
     %Req.Response{
       status: 401,
       body:
         ~s({"error":"invalid_client","error_description":"AADSTS7000222: The provided client secret keys are expired."})
     }}
  end

  defp answer(:post, %{host: "login.microsoftonline.com"}, :replaced) do
    {:ok,
     %Req.Response{
       status: 200,
       body: ~s({"access_token":"fresh","refresh_token":"rotated","expires_in":3600})
     }}
  end

  defp answer(:post, %{host: "graph.microsoft.com"}, _secret) do
    {:ok,
     %Req.Response{
       status: 201,
       body:
         ~s({"id":"room-1","onlineMeeting":{"joinUrl":"https://teams.microsoft.com/l/meetup-join/1"}})
     }}
  end

  defp answer(:get, %{host: "graph.microsoft.com"}, _secret) do
    {:ok,
     %Req.Response{
       status: 200,
       body: Jason.encode!(%{"value" => [], "@odata.deltaLink" => delta_link()})
     }}
  end

  defp refresh_calendar_token(calendar),
    do: perform_job(TokenRefreshJob, %{"integration_id" => calendar.id})

  defp sync_calendar(calendar),
    do: perform_job(RefreshOutlookCalendarWorker, %{"calendar_integration_id" => calendar.id})

  defp create_room(meeting), do: perform_job(VideoRoomWorker, %{"meeting_id" => meeting.id})

  defp health_state(type, integration),
    do: Monitor.get_state(type, integration.id, integration.user_id)

  test "asks no host to reconnect, tells the operator once, and recovers by itself", ctx do
    %{calendar: calendar, teams: teams, meeting: meeting} = ctx

    # Past the failures that would pause either provider for everyone, or
    # call the integrations unhealthy.
    for _round <- 1..6 do
      assert {:error, _reason} = refresh_calendar_token(calendar)
      assert {:error, _reason} = sync_calendar(calendar)

      assert {:error, _reason} =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => calendar.id,
                 "graph_resource_id" => "AAMkADExampleResourceId00001"
               })

      assert {:error, _reason} = create_room(meeting)
      HealthCheck.perform_single_check(:calendar, calendar.id)
      HealthCheck.perform_single_check(:video, teams.id)
    end

    refute Repo.reload!(calendar).needs_reauth
    refute Repo.reload!(teams).needs_reauth
    refute_enqueued(worker: EmailWorker)

    for {type, integration} <- [calendar: calendar, video: teams] do
      assert %{status: :healthy, failures: 0, consecutive_sync_failures: 0} =
               health_state(type, integration)
    end

    assert %{status: :closed} = CalendarCircuitBreaker.status(:outlook)
    assert %{status: :closed} = VideoCircuitBreaker.status(:teams)

    assert [%Error{reason: reason}] = Repo.all(Error)
    assert reason =~ "oauth_client_rejected"

    Agent.update(ctx.secret, fn _state -> :replaced end)

    assert :ok = refresh_calendar_token(calendar)
    assert :ok = sync_calendar(calendar)
    assert :ok = create_room(meeting)

    assert %{sync_error: nil, needs_reauth: false} = Repo.reload!(calendar)
    assert Repo.reload!(meeting).video_room_id == "room-1"
  end
end
