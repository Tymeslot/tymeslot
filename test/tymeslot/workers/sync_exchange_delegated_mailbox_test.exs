defmodule Tymeslot.Workers.SyncExchangeDelegatedMailboxTest do
  @moduledoc """
  The verdict, the stored `sync_error` and the health streak of an Exchange
  sync whose read of another person's mailbox (one the owner added and set
  to block) fails: a refusal of the login, of its busy time or its items, a
  mailbox the server does not have, a 401 or 403 on its read alone, and a
  failure that is not a refusal (any other code, a server error, a timeout).
  Every one completes the cycle; none is taken for a failure of the login's
  own mailbox.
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
  alias Tymeslot.Integrations.Shared.StoredReason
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

      assert notice(integration) ==
               "Tymeslot could not read the calendar of alex@example.com: ask its owner to share it with you, or remove it."
    end

    test "completes on a mailbox the server does not have, saying so", %{
      integration: integration
    } do
      stub_alex_refused("ErrorMailRecipientNotFound")

      assert :ok = run(integration)
      assert sync_failures(integration) == 0

      assert notice(integration) ==
               "The mailbox alex@example.com does not exist on this server."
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

      assert notice(integration) ==
               "Tymeslot could not read the calendar of alex@example.com: ask its owner to share it with you, or remove it."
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

    test "completes on a 401 for the mailbox alone, without asking to reconnect", %{
      integration: integration
    } do
      stub_alex(status: 401)

      assert :ok = run(integration)
      assert sync_failures(integration) == 0

      stored = Repo.reload!(integration)
      refute stored.needs_reauth

      assert notice(stored) ==
               "Tymeslot could not read the calendar of alex@example.com: ask its owner to share it with you, or remove it."
    end

    test "completes on a 403 for the mailbox's items alone, without asking to reconnect", %{
      integration: integration
    } do
      stub_full_sync(
        intervals: %{"user@example.com" => [default_interval()], "alex@example.com" => []},
        find_item: fn body ->
          if body =~ ~s(Id="alex-cal"),
            do: {:status, 403},
            else: ExchangeFixtures.find_item_response()
        end
      )

      assert :ok = run(integration)
      assert sync_failures(integration) == 0

      stored = Repo.reload!(integration)
      refute stored.needs_reauth

      assert notice(stored) ==
               "Tymeslot could not read the calendar of alex@example.com: ask its owner to share it with you, or remove it."
    end

    # Not retried: a retry would read the login's own mailbox again, and the
    # next cycle reads this one again anyway.
    test "completes on a timeout, telling the owner its last busy times are kept", %{
      integration: integration
    } do
      stub_alex(transport_error: :timeout)

      assert :ok = run(integration)
      assert sync_failures(integration) == 0

      assert notice(integration) ==
               "Tymeslot could not reach the mailbox alex@example.com. Its last known busy times are kept until the next sync reads it again."
    end

    test "completes on a server error for the mailbox alone", %{integration: integration} do
      stub_alex(status: 503)

      assert :ok = run(integration)
      assert sync_failures(integration) == 0

      assert notice(integration) ==
               "Tymeslot could not reach the mailbox alex@example.com. Its last known busy times are kept until the next sync reads it again."
    end

    test "completes on any other code the server answers for it", %{integration: integration} do
      stub_alex_refused("ErrorProxyRequestProcessingFailed")

      assert :ok = run(integration)

      assert notice(integration) ==
               "Tymeslot could not reach the mailbox alex@example.com. Its last known busy times are kept until the next sync reads it again."
    end

    test "a failure of the login's own mailbox is still the connection's", %{
      integration: integration
    } do
      stub_full_sync(intervals: %{"user@example.com" => {:status, 401}, "alex@example.com" => []})

      assert {:discard, _reason} = run(integration)
      assert Repo.reload!(integration).needs_reauth
    end
  end

  # The stored notice as the owner reads it.
  defp notice(integration), do: StoredReason.translate(Repo.reload!(integration).sync_error)

  defp sync_failures(integration),
    do:
      Map.get(HealthCheck.sync_failure_counts(:calendar, integration.user_id), integration.id, 0)

  defp stub_alex_refused(code), do: stub_alex(refused: code)

  defp stub_alex([{kind, detail}]) do
    stub_full_sync(
      intervals: %{
        "user@example.com" => [default_interval()],
        "alex@example.com" => {kind, detail}
      }
    )
  end
end
