defmodule Tymeslot.Integrations.Calendar.Outlook.ResumedOutlookTest do
  @moduledoc """
  An Outlook calendar its owner switches off and on again. Its cached events are
  pruned while it is off, and the sync asked for when it is switched on reads
  every calendar in full, after following the changes made in the meantime.

  Only the HTTP client is stubbed, with Graph as this account sees it
  (`Tymeslot.Test.OutlookCalendarFeeds`).
  """

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integration
  @moduletag sync: :mox_global

  import Mox
  import Tymeslot.Test.OutlookCalendarFeeds

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.Management
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPI, as: OutlookCalendarAPI
  alias Tymeslot.Integrations.Calendar.OwnerActions
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Workers.CalendarCachePruneWorker
  alias Tymeslot.Workers.CheckOutlookBookingWorker
  alias Tymeslot.Workers.RefreshOutlookCalendarWorker

  # The circuit breaker runs the reads in its own process.
  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub_with(OutlookCalendarAPIMock, OutlookCalendarAPI)

    start = DateTime.utc_now() |> DateTime.add(30, :day) |> DateTime.truncate(:second)

    integration =
      outlook(
        calendar_list: Enum.take(calendar_list(), 2),
        graph_calendar_feeds: %{
          "own-projects" => %{
            "delta_link" => delta_link("projects"),
            "bootstrapped_at" => DateTime.to_iso8601(DateTime.utc_now(:second)),
            "yielded" => %{}
          }
        }
      )

    ctx = %{integration: integration, start: start}
    cache(ctx, "review", "own-default")
    cache(ctx, "roadmap", "own-projects")
    ctx
  end

  test "shows its unchanged events again with the first sync, in every calendar", ctx do
    serve(ctx, %{})
    switch_off(ctx)
    assert cached(ctx) == %{}

    assert {:ok, %{is_active: true}} = toggle(ctx)

    assert_enqueued(
      worker: RefreshOutlookCalendarWorker,
      args: %{"calendar_integration_id" => ctx.integration.id}
    )

    sync(ctx)

    assert cached(ctx) == %{"review" => "own-default", "roadmap" => "own-projects"}
  end

  test "shows them too when it is switched on by reconnecting the account", ctx do
    serve(ctx, %{})
    switch_off(ctx)

    assert {:ok, %{is_active: true}} =
             Management.reconnect_integration(reload(ctx.integration), %{is_active: true})

    sync(ctx)

    assert cached(ctx) == %{"review" => "own-default", "roadmap" => "own-projects"}
  end

  test "still learns of a booking deleted in Outlook while it was off", ctx do
    meeting =
      insert(:meeting,
        organizer_user_id: ctx.integration.user_id,
        calendar_integration_id: ctx.integration.id,
        provider_event_id: "booked",
        provider_event_ical_uid: "ical-booked",
        seen_calendar_event_id: "booked",
        start_time: ctx.start,
        end_time: DateTime.add(ctx.start, 1, :hour)
      )

    cache(ctx, "booked", "own-default")
    removed = %{"id" => "booked", "@removed" => %{"reason" => "deleted"}}
    serve(ctx, %{{:link, "default"} => page([removed], "default")})
    switch_off(ctx)

    assert {:ok, %{is_active: true}} = toggle(ctx)
    sync(ctx)

    assert [%{args: args}] = all_enqueued(worker: CheckOutlookBookingWorker)
    assert %{"event_id" => "booked", "uid" => "ical-booked"} = args
    assert Repo.reload!(meeting).status == :confirmed
    refute Map.has_key?(cached(ctx), "booked")
  end

  test "keeps each calendar's sync position, and that it was read before", ctx do
    integration = reload(ctx.integration)
    switch_off(ctx)
    assert {:ok, _on} = toggle(ctx)

    feed = feed(integration, "own-projects")
    assert feed["bootstrapped_at"] =~ "1970-01-01"
    assert feed["delta_link"] == delta_link("projects")
    assert feed["yielded"] == %{}
    assert reload(integration).graph_delta_link == delta_link("default")
  end

  test "is not read in full again for being reconnected while it was on", ctx do
    before = reload(ctx.integration)

    assert {:ok, _reconnected} =
             Management.reconnect_integration(before, %{is_active: true})

    assert %{last_full_sync_at: at, graph_calendar_feeds: feeds} = reload(ctx.integration)
    assert {at, feeds} == {before.last_full_sync_at, before.graph_calendar_feeds}
  end

  test "one never read stays so", ctx do
    ctx.integration
    |> Changeset.change(
      is_active: false,
      last_full_sync_at: nil,
      graph_calendar_feeds: %{"own-projects" => %{"yielded" => %{}}}
    )
    |> Repo.update!()

    assert {:ok, %{is_active: true}} = toggle(ctx)

    assert %{last_full_sync_at: nil, graph_calendar_feeds: feeds} = reload(ctx.integration)
    assert feeds == %{"own-projects" => %{"yielded" => %{}}}
  end

  defp switch_off(ctx) do
    assert {:ok, %{is_active: false}} = toggle(ctx)
    assert :ok = perform_job(CalendarCachePruneWorker, %{})
  end

  defp toggle(%{integration: %{user_id: user_id, id: id}}),
    do: OwnerActions.toggle_integration(user_id, id)

  # As the sync a switch-on asks for is run.
  defp sync(%{integration: %{id: id}}),
    do:
      assert(:ok = perform_job(RefreshOutlookCalendarWorker, %{"calendar_integration_id" => id}))

  # The delta links have nothing new unless `feeds` says so.
  defp serve(ctx, feeds) do
    graph(
      Map.merge(
        %{
          {:start, "own-default"} => page([listed(ctx, "review")], "default"),
          {:link, "projects"} => page([], "projects"),
          {:start, "own-projects"} => page([listed(ctx, "roadmap")], "projects")
        },
        feeds
      )
    )
  end

  defp listed(ctx, id) do
    to = DateTime.add(ctx.start, 1, :hour)
    event(id, id, DateTime.to_iso8601(ctx.start), DateTime.to_iso8601(to))
  end

  defp cache(ctx, id, calendar_id) do
    insert(:provider_calendar_event,
      calendar_integration: ctx.integration,
      provider: "outlook",
      provider_calendar_id: calendar_id,
      provider_event_id: id,
      uid: "ical-#{id}",
      start_at: ctx.start,
      end_at: DateTime.add(ctx.start, 1, :hour)
    )
  end

  # The calendar each cached event is filed under, by its id.
  defp cached(ctx) do
    ProviderCalendarEventSchema
    |> Repo.all_by(calendar_integration_id: ctx.integration.id)
    |> Map.new(&{&1.provider_event_id, &1.provider_calendar_id})
  end
end
