defmodule Tymeslot.Workers.RenewWebhookChannelsFirstRegistrationTest do
  @moduledoc """
  The per-integration job of `RenewWebhookChannelsWorker` where there is no
  channel to renew: a calendar connected before push was set up, whose first
  one the daily run's backfill asks for, and one whose credentials cannot be
  read.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :workers
  @moduletag :calendar

  use Oban.Testing, repo: Tymeslot.Repo
  import Mox

  alias Tymeslot.Repo
  alias Tymeslot.Workers.RenewWebhookChannelsWorker

  setup :verify_on_exit!

  defp renew(integration) do
    perform_job(RenewWebhookChannelsWorker, %{
      "calendar_integration_id" => integration.id,
      "provider" => integration.provider
    })
  end

  for {provider, api, register} <- [
        {"google", GoogleCalendarAPIMock, :register_push_channel},
        {"outlook", OutlookCalendarAPIMock, :register_graph_subscription}
      ] do
    test "registers the first push channel of a connected #{provider} calendar" do
      %{id: id} = integration = insert(:calendar_integration, provider: unquote(provider))
      assert {integration.google_channel_id, integration.graph_subscription_id} == {nil, nil}

      expect(unquote(api), unquote(register), fn %{id: ^id} = registered -> {:ok, registered} end)

      assert :ok = renew(integration)
    end

    # No provider call is expected: there is no token to make it with.
    test "flags a #{provider} calendar whose credentials no longer decrypt, and discards" do
      integration =
        insert(:calendar_integration,
          provider: unquote(provider),
          access_token_encrypted: :crypto.strong_rand_bytes(40),
          refresh_token_encrypted: :crypto.strong_rand_bytes(40)
        )

      assert {:discard, reason} = renew(integration)
      assert RenewWebhookChannelsWorker.expected_outcome?(reason)
      assert Repo.reload!(integration).needs_reauth
    end
  end
end
