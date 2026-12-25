defmodule Tymeslot.Workers.SyncExchangeBusyMailboxTest do
  @moduledoc """
  Syncing a calendar with more events than the Exchange server lists at once:
  the dashboard shows all of them, or, where not even one day can be listed in
  full, all of the rest and what is known of that day.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.ExchangeSyncStubs, only: [age_last_full_sync: 1, grid_rows: 1]

  @moduletag :workers
  @moduletag :calendar
  @moduletag :integrations

  alias Tymeslot.ExchangeCase
  alias Tymeslot.ExchangeMailbox
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.HealthCheck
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

  # One day holds eight events, two of them shown before it became too full.
  describe "a day with more events than the server lists" do
    setup ctx do
      assert :ok = sync(ctx.integration)

      full_day = DateTime.add(ctx.later, 20, :day)
      ExchangeMailbox.crowd(ctx.mailbox, "main-folder", full_day, 2, :at_once)
      assert :ok = sync(ctx.integration)
      assert length(shown(ctx)) == 8

      ExchangeMailbox.crowd(ctx.mailbox, "main-folder", full_day, 6, :at_once)

      %{full_day: full_day}
    end

    test "keeps what was shown of it, and takes in the rest of the calendar", ctx do
      ExchangeMailbox.limit_find(ctx.mailbox, 3, :refused)
      put_event(ctx, "Elsewhere", DateTime.add(ctx.later, 5, :day))
      [gone | _rest] = Enum.sort(ids_away_from(ctx, ctx.full_day))
      ExchangeMailbox.remove(ctx.mailbox, gone)

      notice = read_in_full_with_notice(ctx)
      assert notice =~ "more events than the server will list"

      assert length(shown_on(ctx, ctx.full_day)) == 2
      assert "Elsewhere" in titles(ctx)
      # Six earlier events less the deleted one, and the new one.
      assert length(shown(ctx)) == 2 + 5 + 1
    end

    test "shows what the server did list of it", ctx do
      ExchangeMailbox.limit_find(ctx.mailbox, 3, :cut)

      assert read_in_full_with_notice(ctx) =~ "more events than the server will list"
      assert length(shown_on(ctx, ctx.full_day)) >= 3
    end

    test "neither fails the connection nor holds up the busy times", ctx do
      ExchangeMailbox.limit_find(ctx.mailbox, 3, :refused)
      busy = DateTime.add(ctx.later, 5, :day)
      put_event(ctx, "Elsewhere", busy)

      read_in_full_with_notice(ctx)

      %{id: id, user_id: user_id} = ctx.integration
      assert Map.get(HealthCheck.sync_failure_counts(:calendar, user_id), id, 0) == 0

      assert Enum.any?(
               Repo.all_by(ProviderCalendarEventSchema,
                 calendar_integration_id: ctx.integration.id,
                 role: "busy_only"
               ),
               &(DateTime.compare(&1.start_at, busy) == :eq)
             )
    end

    test "is listed again only a day later, while changes keep coming in", ctx do
      ExchangeMailbox.limit_find(ctx.mailbox, 3, :refused)
      notice = read_in_full_with_notice(ctx)
      listings = listings(ctx)

      put_event(ctx, "Added since", ctx.full_day)

      assert :ok = sync(ctx.integration)
      assert listings(ctx) == listings
      assert "Added since" in titles(ctx)
      assert Repo.reload!(ctx.integration).sync_error == notice

      assert read_in_full_with_notice(ctx) == notice
      assert listings(ctx) > listings
    end

    test "is no longer told of once the server lists it", ctx do
      ExchangeMailbox.limit_find(ctx.mailbox, 3, :refused)
      assert read_in_full_with_notice(ctx) =~ "more events than the server will list"

      ExchangeMailbox.limit_find(ctx.mailbox, 100)

      assert :ok = read_in_full(ctx)
      assert length(shown_on(ctx, ctx.full_day)) == 8
      assert :ok = sync(ctx.integration)
      assert Repo.reload!(ctx.integration).sync_error == nil
    end

    test "leaves a calendar alone in which nothing can be listed", ctx do
      ExchangeMailbox.limit_find(ctx.mailbox, 0, :refused)

      assert read_in_full_with_notice(ctx) =~ "more events than the server will list"
      assert length(shown(ctx)) == 8

      # It does not go through every day of the two years.
      assert listings(ctx) < 100
    end
  end

  defp sync(integration),
    do: perform_job(SyncExchangeCalendarWorker, %{"calendar_integration_id" => integration.id})

  # A cycle that finds its last full read a day old reads in full again.
  defp read_in_full(ctx) do
    ctx.integration |> Repo.reload!() |> age_last_full_sync() |> sync()
  end

  # Completed, and with something to tell the owner.
  defp read_in_full_with_notice(ctx) do
    assert :ok = read_in_full(ctx)
    assert %{sync_error: "One or more days" <> _rest = notice} = Repo.reload!(ctx.integration)
    notice
  end

  defp put_event(ctx, title, start) do
    ExchangeMailbox.put(ctx.mailbox, %{
      "Subject" => title,
      "Start" => DateTime.to_iso8601(start),
      "End" => start |> DateTime.add(1, :hour) |> DateTime.to_iso8601()
    })
  end

  defp ids_away_from(ctx, day) do
    for {id, item} <- ExchangeMailbox.items(ctx.mailbox),
        item["Start"] != DateTime.to_iso8601(day),
        item["Subject"] == "Earlier",
        do: id
  end

  defp listings(ctx), do: ctx.mailbox |> ExchangeMailbox.requests("FindItem") |> length()

  defp shown(ctx), do: grid_rows(ctx.integration)

  defp shown_on(ctx, start),
    do: Enum.filter(shown(ctx), &(DateTime.compare(&1.start_at, start) == :eq))

  defp titles(ctx), do: Enum.map(shown(ctx), & &1.summary)
end
