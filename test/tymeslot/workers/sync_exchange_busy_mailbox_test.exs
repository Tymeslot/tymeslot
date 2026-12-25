defmodule Tymeslot.Workers.SyncExchangeBusyMailboxTest do
  @moduledoc """
  Syncing a calendar with more events than the Exchange server lists at once:
  the dashboard shows all of them, or, where not even one day can be listed in
  full, keeps what it had.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.ExchangeSyncStubs, only: [grid_rows: 1]

  @moduletag :workers
  @moduletag :calendar
  @moduletag :integrations

  alias Ecto.Changeset
  alias Tymeslot.ExchangeCase
  alias Tymeslot.ExchangeMailbox
  alias Tymeslot.Repo
  alias Tymeslot.Workers.SyncExchangeCalendarWorker

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    ExchangeCase.reset_breaker()

    mailbox = ExchangeMailbox.start()
    integration = ExchangeMailbox.integration(insert(:user))
    later = DateTime.add(DateTime.utc_now(:second), 100, :day)

    # Six events up to a hundred days ahead, of which the server lists three.
    ExchangeMailbox.crowd(mailbox, "main-folder", later, 6)

    %{mailbox: mailbox, integration: integration, later: later}
  end

  for past_limit <- [:cut, :refused] do
    test "shows every event of a calendar whose listing is #{past_limit}", ctx do
      ExchangeMailbox.limit_find(ctx.mailbox, 3, unquote(past_limit))

      assert :ok = sync(ctx.integration)
      assert length(shown(ctx)) == 6
    end
  end

  test "keeps the events shown when one day has more than the server lists", ctx do
    assert :ok = sync(ctx.integration)
    assert length(shown(ctx)) == 6

    ExchangeMailbox.limit_find(ctx.mailbox, 3)
    ExchangeMailbox.crowd(ctx.mailbox, "main-folder", ctx.later, 4, :at_once)

    # The next cycle reads the calendar in full again.
    integration =
      ctx.integration
      |> Repo.reload!()
      |> Changeset.change(last_full_sync_at: DateTime.add(DateTime.utc_now(:second), -3, :day))
      |> Repo.update!()

    assert {:discard, reason} = sync(integration)
    assert SyncExchangeCalendarWorker.expected_outcome?(reason)

    assert Repo.reload!(integration).sync_error =~ "more events than the server will list"
    assert length(shown(ctx)) == 6
  end

  defp sync(integration),
    do: perform_job(SyncExchangeCalendarWorker, %{"calendar_integration_id" => integration.id})

  defp shown(ctx), do: grid_rows(ctx.integration)
end
