defmodule Tymeslot.Integrations.Video.Providers.TeamsProvider.RevokedGrantTest do
  @moduledoc """
  A Teams grant refused while refreshing is its owner's to fix: the
  integration is flagged, which emails the owner, and room creation fails as
  unauthorised, the reason it treats as final, instead of as provider text it
  would retry as an outage. However many owners meet one, video stays
  available to everybody else.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :integrations
  @moduletag :video

  import Mox

  alias Tymeslot.Integrations.Video.CircuitBreaker, as: VideoCircuitBreaker
  alias Tymeslot.Integrations.Video.EventDetails
  alias Tymeslot.Integrations.Video.Providers.ProviderAdapter
  alias Tymeslot.Integrations.Video.VideoIntegrationQueries
  alias Tymeslot.Integrations.Video.VideoIntegrationSchema
  alias Tymeslot.TeamsOAuthHelperMock
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!

  # A host whose token expired asks for a room, and the refresh is refused.
  defp create_room_refused_with(code) do
    user = insert(:user)
    expired_at = DateTime.add(DateTime.utc_now(), -3600, :second)

    {:ok, integration} =
      VideoIntegrationQueries.create(%{
        user_id: user.id,
        name: "Teams",
        provider: "teams",
        tenant_id: "t1",
        teams_user_id: "u1",
        access_token: "expired",
        refresh_token: "refresh",
        token_expires_at: expired_at,
        oauth_scope: "Calendars.ReadWrite"
      })

    config = %{
      access_token: "expired",
      refresh_token: "refresh",
      token_expires_at: expired_at,
      integration_id: integration.id,
      user_id: user.id,
      oauth_scope: "Calendars.ReadWrite",
      event_details: %EventDetails{
        summary: "Quarterly review",
        start_time: ~U[2030-03-14 09:30:00Z],
        end_time: ~U[2030-03-14 10:15:00Z]
      }
    }

    expect(TeamsOAuthHelperMock, :validate_token, fn ^config -> {:ok, :needs_refresh} end)

    expect(TeamsOAuthHelperMock, :refresh_access_token, fn "refresh", _scope, _opts ->
      {:error, "Token refresh failed: #{code}"}
    end)

    {integration, ProviderAdapter.create_meeting_room(:teams, config)}
  end

  # Enough hosts in a row to open the breaker, did their refusals count.
  defp hosts_to_open_breaker,
    do: 1..(VideoCircuitBreaker.status(:teams).config.failure_threshold + 1)

  for code <- ~w(invalid_grant interaction_required consent_required) do
    test "a refresh refused with #{code} flags each host and leaves the breaker closed" do
      for _host <- hosts_to_open_breaker() do
        assert {integration, {:error, :unauthorized}} = create_room_refused_with(unquote(code))

        assert Repo.get!(VideoIntegrationSchema, integration.id).needs_reauth

        assert_enqueued(
          worker: EmailWorker,
          args: %{
            "action" => "send_integration_reauth_notification",
            "integration_id" => integration.id
          }
        )
      end

      assert %{status: :closed} = VideoCircuitBreaker.status(:teams)
    end
  end

  test "any other refusal of the request flags nobody and leaves the breaker closed" do
    for _host <- hosts_to_open_breaker() do
      assert {integration, {:error, "Token refresh failed: invalid_scope"}} =
               create_room_refused_with("invalid_scope")

      refute Repo.get!(VideoIntegrationSchema, integration.id).needs_reauth
    end

    assert %{status: :closed} = VideoCircuitBreaker.status(:teams)
  end

  test "an outage the provider reports as an OAuth error opens the breaker" do
    for _host <- hosts_to_open_breaker(),
        do: create_room_refused_with("temporarily_unavailable")

    assert %{status: :open} = VideoCircuitBreaker.status(:teams)
  end
end
