defmodule Tymeslot.Workers.SyncExchangeDelegatedMailboxTest do
  @moduledoc """
  The verdict, the stored `sync_error` and the health streak of an Exchange
  sync whose read of another person's mailbox (one the owner added and set
  to block) fails: a refusal of the login, of its busy time or its items, a
  mailbox the server does not have, any other code the server answers for
  it, and a server error.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.ExchangeSyncStubs
  import Tymeslot.Factory

  @moduletag :workers
  @moduletag :calendar
  @moduletag :integrations

  alias Tymeslot.ExchangeCase
  alias Tymeslot.ExchangeFixtures
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.HealthCheck
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption

  @base_url "https://delegated.example.com/EWS/Exchange.asmx"

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    ExchangeCase.reset_breaker(@base_url)
    :ok
  end

  describe "another person's mailbox failing" do
    setup do
      integration =
        insert(:calendar_integration,
          provider: "exchange",
          base_url: @base_url,
          username_encrypted: Encryption.encrypt("user@example.com"),
          password_encrypted: Encryption.encrypt("secret"),
          provider_account_email: "user@example.com",
          calendar_list: [
            %CalendarEntry{
              id: "alex-cal",
              name: "Calendar",
              owner_address: "alex@example.com",
              selected: true,
              blocks_availability: true
            }
          ]
        )

      %{integration: integration}
    end

    # The login's own mailbox synced, so the cycle completed: nothing is
    # retried or raised to an operator, the connection does not count as
    # failing, and the owner is told what to do about the mailbox.
    test "completes on a refusal of the login, asking the owner to have it shared", %{
      integration: integration
    } do
      stub_alex_refused("ErrorNoFreeBusyAccess")
      Phoenix.PubSub.subscribe(Tymeslot.PubSub, "calendar_events:#{integration.user_id}")

      assert :ok = run(integration)
      assert sync_failures(integration) == 0

      # The open calendar is told the account synced, not that it failed, so
      # it agrees with the connection's card.
      refute_received {:calendar_sync_failed, _user_id, _integration_id}

      assert Repo.reload!(integration).sync_error ==
               "Tymeslot could not read the busy times of a mailbox you added: ask its owner to share their calendar with you, or remove it."
    end

    test "completes on a mailbox the server does not have, saying so", %{
      integration: integration
    } do
      stub_alex_refused("ErrorMailRecipientNotFound")

      assert :ok = run(integration)
      assert sync_failures(integration) == 0

      assert Repo.reload!(integration).sync_error ==
               "A mailbox you added does not exist on this server."
    end

    # The live case: the owner withdrew the login's rights to their folder,
    # which the item read is refused for as well as the busy time.
    test "completes when the mailbox's calendar refuses its items", %{
      integration: integration
    } do
      stub_full_sync(
        intervals: %{"user@example.com" => [default_interval()], "alex@example.com" => []},
        find_item: fn body ->
          if body =~ ~s(Id="alex-cal"),
            do: ExchangeFixtures.failed_response("FindItem", "ErrorAccessDenied"),
            else: ExchangeFixtures.find_item_response()
        end
      )

      assert :ok = run(integration)
      assert sync_failures(integration) == 0

      assert Repo.reload!(integration).sync_error ==
               "Tymeslot could not read the busy times of a mailbox you added: ask its owner to share their calendar with you, or remove it."
    end

    test "breaks a streak of failed syncs, and the next clean one clears the notice", %{
      integration: integration
    } do
      HealthCheck.record_sync_failure(:calendar, integration)
      stub_alex_refused("ErrorNoFreeBusyAccess")

      assert :ok = run(integration)
      assert sync_failures(integration) == 0

      stub_full_sync(
        intervals: %{"user@example.com" => [default_interval()], "alex@example.com" => []}
      )

      assert :ok = run(integration)
      assert Repo.reload!(integration).sync_error == nil
    end

    test "retries any other code the server answers for it", %{integration: integration} do
      stub_alex_refused("ErrorProxyRequestProcessingFailed")

      assert {:error,
              {:delegated_mailbox_unreachable, "alex@example.com",
               "ErrorProxyRequestProcessingFailed"}} = run(integration)

      assert Repo.reload!(integration).sync_error ==
               "Tymeslot could not complete the request against the calendar server."
    end

    test "discards a server error as one on the login's own mailbox", %{integration: integration} do
      stub_full_sync(
        intervals: %{
          "user@example.com" => [default_interval()],
          "alex@example.com" => {:status, 503}
        }
      )

      assert {:discard, reason} = run(integration)
      assert reason =~ "server error"
      assert Repo.reload!(integration).sync_error =~ "Tymeslot will retry automatically"
    end
  end

  defp sync_failures(integration),
    do:
      Map.get(HealthCheck.sync_failure_counts(:calendar, integration.user_id), integration.id, 0)

  defp stub_alex_refused(code) do
    stub_full_sync(
      intervals: %{
        "user@example.com" => [default_interval()],
        "alex@example.com" => {:refused, code}
      }
    )
  end
end
