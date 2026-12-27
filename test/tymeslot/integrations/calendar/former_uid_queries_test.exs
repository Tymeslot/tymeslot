defmodule Tymeslot.Integrations.Calendar.FormerUidQueriesTest do
  @moduledoc """
  Which cached row an event's former uid stands for, and that all kept by that
  uid follows it. Whole syncs that hand rows over are in
  `Tymeslot.Integrations.Calendar.CalDAV.OwnZoneSeriesTest`.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar

  alias Tymeslot.AccountLimits.SendingBudget.ChargedRecipientQueries
  alias Tymeslot.Integrations.Calendar.ColourOverride
  alias Tymeslot.Integrations.Calendar.ColourOverrideQueries
  alias Tymeslot.Integrations.Calendar.FormerUidQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.UndeliveredUpdateSchema
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntrySchema

  @first ~U[2026-06-01 09:00:00Z]
  @address :crypto.hash(:sha256, "ada@example.com")

  setup do
    user = insert(:user)
    %{user: user, integration: insert(:calendar_integration, user: user, provider: "caldav")}
  end

  defp cache(integration, uid, start \\ @first) do
    insert(:provider_calendar_event,
      calendar_integration: integration,
      provider: "caldav",
      uid: uid,
      start_at: start,
      end_at: DateTime.add(start, 1, :hour),
      provider_metadata: %{"start_time" => DateTime.to_iso8601(@first)}
    )
  end

  defp claim(former, uid, held \\ {:series_start, @first}),
    do: {former, %{uid: uid, recurrence_id: nil, held: held}}

  test "each thing kept by a former uid follows its row, whatever else is kept", ctx do
    %{user: user, integration: integration} = ctx
    for n <- 1..4, do: cache(integration, "old-#{n}")

    {:ok, _set} = ColourOverrideQueries.set_external(user.id, integration.id, "old-1", "sage")

    Repo.insert!(%UndeliveredUpdateSchema{
      calendar_integration_id: integration.id,
      event_uid: "old-2",
      email: "ada@example.com",
      failed_at: DateTime.utc_now(:second)
    })

    Repo.insert!(%SeriesEntrySchema{
      calendar_integration_id: integration.id,
      series_address: "series",
      entry_uid: "old-3",
      sent_sequence: 1
    })

    ChargedRecipientQueries.record(user.id, "old-4", [@address])

    claims = for n <- 1..4, do: claim("old-#{n}", "new-#{n}")
    assert :ok = FormerUidQueries.take_over(integration.id, claims)

    assert [%{provider_uid: "new-1"}] = Repo.all(ColourOverride)
    assert [%{event_uid: "new-2"}] = Repo.all(UndeliveredUpdateSchema)
    assert [%{filed_uid: "new-3", entry_uid: "old-3"}] = Repo.all(SeriesEntrySchema)

    assert ChargedRecipientQueries.recorded(user.id, "new-4", [@address]) ==
             MapSet.new([@address])
  end

  test "a row is taken over only when it holds what the claim says", %{integration: integration} do
    row = cache(integration, "old")
    later = DateTime.add(@first, 1, :hour)

    for held <- [{:series_start, later}, {:start, later}] do
      assert :ok = FormerUidQueries.take_over(integration.id, [claim("old", "new", held)])
      assert Repo.reload!(row).uid == "old"
    end

    assert :ok =
             FormerUidQueries.take_over(integration.id, [claim("old", "new", {:start, @first})])

    assert Repo.reload!(row).uid == "new"
  end

  # In whatever order the database takes them, here that of their ids: no row
  # meets its new uid still in use.
  test "every row of a long run moves to the uid of the one beside it", ctx do
    Repo.query!("SET LOCAL enable_nestloop = off")
    Repo.query!("SET LOCAL enable_hashjoin = off")
    ids = for n <- 1..600, do: {n, cache(ctx.integration, "uid-#{n}").id}

    for {numbers, step} <- [{1..600, -1}, {599..0//-1, 1}] do
      claims = for n <- numbers, do: claim("uid-#{n}", "uid-#{n + step}")
      assert :ok = FormerUidQueries.take_over(ctx.integration.id, claims)
    end

    now = ProviderCalendarEventSchema |> Repo.all() |> Map.new(&{&1.id, &1.uid})
    assert now == Map.new(ids, fn {n, id} -> {id, "uid-#{n}"} end)
  end
end
