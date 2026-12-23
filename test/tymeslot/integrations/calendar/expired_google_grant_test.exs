defmodule Tymeslot.Integrations.Calendar.ExpiredGoogleGrantTest do
  @moduledoc """
  A Google calendar whose grant is gone stays flagged and connected, and
  Google is not asked about it again until its owner reconnects it: not by the
  hourly token refresh, not by the health check, and it is not paused for a
  health nobody is checking any more. Every other flagged calendar is still
  looked after.
  """
  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :integrations

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationWebhookQueries
  alias Tymeslot.Integrations.HealthCheck.IntegrationHealthStateQueries
  alias Tymeslot.Integrations.HealthCheck.IntegrationHealthStateSchema
  alias Tymeslot.Integrations.Shared.ReauthHandling
  alias Tymeslot.Integrations.Telemetry
  alias Tymeslot.Security.Encryption

  test "is neither refreshed, checked nor paused" do
    integration = flagged("google", :expired_grant)

    refute refreshed?(integration)
    refute checked?(integration)
    refute pausable?(integration)

    assert %{is_active: true, needs_reauth: true} = Repo.reload!(integration)
  end

  test "is looked after again once its owner reconnects it" do
    integration = flagged("google", :expired_grant)

    {:ok, _reconnected} =
      CalendarIntegrationQueries.update_credentials(Repo.reload!(integration), %{
        access_token: "fresh"
      })

    assert %{needs_reauth: false, reauth_cause: nil} = Repo.reload!(integration)
    assert refreshed?(integration)
    assert checked?(integration)
    assert pausable?(integration)
  end

  describe "flagged again for another cause" do
    test "keeps its cause and message, so Google is still not asked" do
      integration = flagged("google", :expired_grant)

      for cause <- [:rejected_credentials, :calendar_gone, :other] do
        assert {:ok, %{reauth_cause: :expired_grant, sync_error: "Reconnect, please."}, false} =
                 CalendarIntegrationQueries.flag_needs_reauth(integration, "Refused.", cause)

        assert %{needs_reauth: true, reauth_cause: :expired_grant} = Repo.reload!(integration)
        assert Repo.reload!(integration).sync_error == "Reconnect, please."
      end

      refute refreshed?(integration)
      refute checked?(integration)
    end

    test "takes a new message for the same cause" do
      integration = flagged("google", :expired_grant)

      assert {:ok, %{sync_error: "Revoked."}, false} =
               CalendarIntegrationQueries.flag_needs_reauth(
                 integration,
                 "Revoked.",
                 :expired_grant
               )

      assert Repo.reload!(integration).sync_error == "Revoked."
    end

    test "is flagged anew once its owner had reconnected it" do
      integration = flagged("google", :expired_grant)

      {:ok, _reconnected} =
        CalendarIntegrationQueries.update_credentials(Repo.reload!(integration), %{
          access_token: "fresh"
        })

      assert {:ok, %{reauth_cause: :rejected_credentials}, true} =
               CalendarIntegrationQueries.flag_needs_reauth(
                 integration,
                 "Refused.",
                 :rejected_credentials
               )

      assert %{sync_error: "Refused."} = Repo.reload!(integration)
    end

    test "takes the latest cause on another provider, or for any other first cause" do
      for {provider, first} <- [{"outlook", :expired_grant}, {"google", :calendar_gone}] do
        integration = flagged(provider, first)

        assert {:ok, _reflagged, false} =
                 CalendarIntegrationQueries.flag_needs_reauth(
                   integration,
                   "Refused.",
                   :rejected_credentials
                 )

        assert %{reauth_cause: :rejected_credentials, sync_error: "Refused."} =
                 Repo.reload!(integration)
      end
    end

    test "is reported gone when the row is" do
      integration = flagged("google", :expired_grant)
      Repo.delete!(integration)

      assert {:error, :not_found} =
               CalendarIntegrationQueries.flag_needs_reauth(integration, "Refused.", :other)
    end
  end

  # The booking calendar being gone says nothing about the grant, and a
  # Microsoft refresh token lapses unless it is used.
  for {provider, cause} <- [
        {"google", :calendar_gone},
        {"google", :rejected_credentials},
        {"outlook", :expired_grant}
      ] do
    test "a #{provider} calendar flagged as #{cause} is still refreshed and checked, but not paused" do
      integration = flagged(unquote(provider), unquote(cause))

      assert refreshed?(integration)
      assert checked?(integration)
      refute pausable?(integration)
    end
  end

  test "a Google calendar flagged before causes were recorded is still refreshed and checked" do
    integration = flagged("google", :expired_grant)
    integration |> Repo.reload!() |> Changeset.change(reauth_cause: nil) |> Repo.update!()

    assert refreshed?(integration)
    assert checked?(integration)
    refute pausable?(integration)

    # The refusal that refresh meets records the cause.
    assert :ok = ReauthHandling.flag(:calendar, Repo.reload!(integration), :expired_grant)
    refute refreshed?(integration)
  end

  test "a sync that read the calendar clears the cause with the flag" do
    integration = flagged("google", :calendar_gone)

    {:ok, _cleared} = CalendarIntegrationQueries.clear_reauth_flag(Repo.reload!(integration))

    assert %{needs_reauth: false, reauth_cause: nil} = Repo.reload!(integration)
  end

  # A cause the column does not know would make the flag itself fail.
  test "every cause an integration can be flagged with can be stored" do
    assert Enum.sort(Ecto.Enum.values(CalendarIntegrationSchema, :reauth_cause)) ==
             Enum.sort(Telemetry.reauth_causes())
  end

  defp flagged(provider, cause) do
    integration =
      insert(:calendar_integration,
        provider: provider,
        is_active: true,
        refresh_token_encrypted: Encryption.encrypt("refresh"),
        token_expires_at: DateTime.add(DateTime.utc_now(:second), -60)
      )

    {:ok, _flagged, true} =
      CalendarIntegrationQueries.flag_needs_reauth(integration, "Reconnect, please.", cause)

    %IntegrationHealthStateSchema{}
    |> IntegrationHealthStateSchema.changeset(%{
      integration_type: :calendar,
      integration_id: integration.id,
      user_id: integration.user_id,
      status: :unhealthy,
      failures: 5,
      consecutive_hard_failures: 5,
      successes: 0,
      backoff_ms: :timer.hours(1),
      last_check_at: DateTime.add(DateTime.utc_now(), -2, :hour),
      last_error_class: :hard,
      became_unhealthy_at: DateTime.add(DateTime.utc_now(), -30, :day)
    })
    |> Repo.insert!()

    integration
  end

  defp refreshed?(%{id: id, provider: provider}) do
    soon = DateTime.add(DateTime.utc_now(), 2, :hour)

    expiring =
      case provider do
        "google" -> CalendarIntegrationWebhookQueries.list_expiring_google_tokens(soon)
        "outlook" -> CalendarIntegrationWebhookQueries.list_expiring_outlook_tokens(soon)
      end

    id in Enum.map(expiring, & &1.id)
  end

  defp checked?(%{id: id}) do
    due = IntegrationHealthStateQueries.due(:calendar, DateTime.utc_now())
    id in Enum.map(due, & &1.id)
  end

  defp pausable?(%{id: id}) do
    cutoff = DateTime.add(DateTime.utc_now(), -14, :day)
    pausable = IntegrationHealthStateQueries.list_pausable(:calendar, cutoff, 5)
    id in Enum.map(pausable, & &1.integration_id)
  end
end
