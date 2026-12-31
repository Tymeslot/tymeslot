defmodule Tymeslot.Integrations.Calendar.FormerUidQueriesTest do
  @moduledoc """
  Which cached row an event's former uid stands for, and that all kept by that
  uid follows it. Whole syncs that hand rows over are in
  `Tymeslot.Integrations.Calendar.CalDAV.OwnZoneSeriesTest`.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar

  alias Ecto.Changeset
  alias Oban.Job
  alias Tymeslot.AccountLimits.SendingBudget.ChargedRecipientQueries
  alias Tymeslot.Integrations.Calendar.ColourOverride
  alias Tymeslot.Integrations.Calendar.ColourOverrideQueries
  alias Tymeslot.Integrations.Calendar.FormerUidQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.UndeliveredUpdateSchema
  alias Tymeslot.Meetings.AttendeeNotifications.MembershipWorker
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntrySchema
  alias Tymeslot.Workers.CalendarEventDeleteWorker
  alias Tymeslot.Workers.ColourWriteBackWorker
  alias Tymeslot.Workers.EmailWorker

  @first ~U[2026-06-01 09:00:00Z]
  # Its `ical_uid` is the one the guests' calendars hold, whatever the cache does.
  @update %{"action" => "send_event_update_notification", "ical_uid" => "old"}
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

  test "the unfinished jobs for a former uid follow its row", ctx do
    %{integration: %{id: id}} = ctx
    other_id = insert(:calendar_integration, user: ctx.user, provider: "caldav").id
    cache(ctx.integration, "old")

    jobs = [
      {CalendarEventDeleteWorker, %{"calendar_integration_id" => id, "uid" => "old"}},
      {MembershipWorker, %{"calendar_integration_id" => id, "uid" => "old"}},
      {ColourWriteBackWorker, %{"integration_id" => id, "uid" => "old", "user_id" => 1}},
      {EmailWorker, Map.merge(@update, %{"integration_id" => id, "event_uid" => "old"})}
    ]

    moved =
      for {{worker, args}, state} <-
            Enum.zip(jobs, ~w(scheduled available retryable executing)),
          do: args |> Job.new(worker: worker, state: state) |> Repo.insert!()

    left =
      for {worker, args} <- [
            {CalendarEventDeleteWorker, %{"calendar_integration_id" => other_id, "uid" => "old"}},
            {EmailWorker, %{"action" => "send_calendar_invitation", "event_uid" => "old"}}
          ],
          do: args |> Job.new(worker: worker) |> Repo.insert!()

    assert :ok = FormerUidQueries.take_over(id, [claim("old", "new")])

    assert Enum.map(moved, &Repo.reload!(&1).args) == [
             %{"calendar_integration_id" => id, "uid" => "new"},
             %{"calendar_integration_id" => id, "uid" => "new"},
             %{"integration_id" => id, "uid" => "new", "user_id" => 1},
             Map.merge(@update, %{"integration_id" => id, "event_uid" => "new"})
           ]

    assert Enum.map(left, &Repo.reload!(&1).args) == Enum.map(left, & &1.args)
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

  test "a row merged into the event's own leaves it all that was kept by its uid", ctx do
    %{user: user, integration: integration} = ctx
    former = cache(integration, "old")
    own = cache(integration, "new")

    former
    |> Changeset.change(last_notified_state: %{"summary" => "As told"}, ical_sequence: 4)
    |> Repo.update!()

    {:ok, _set} = ColourOverrideQueries.set_external(user.id, integration.id, "old", "sage")

    Repo.insert!(%UndeliveredUpdateSchema{
      calendar_integration_id: integration.id,
      event_uid: "old",
      email: "ada@example.com",
      failed_at: DateTime.utc_now(:second)
    })

    ChargedRecipientQueries.record(user.id, "old", [@address])

    assert :ok = FormerUidQueries.unite(integration.id, [claim("old", "new", nil)])

    assert [row] = Repo.all(ProviderCalendarEventSchema)
    assert %{uid: "new", last_notified_state: %{"summary" => "As told"}, ical_sequence: 4} = row
    assert row.id == own.id
    assert [%{provider_uid: "new", colour: "sage"}] = Repo.all(ColourOverride)
    assert [%{event_uid: "new"}] = Repo.all(UndeliveredUpdateSchema)

    assert ChargedRecipientQueries.recorded(user.id, "new", [@address]) ==
             MapSet.new([@address])
  end

  test "several rows merged into the event's own each leave it what they kept", ctx do
    %{integration: integration} = ctx
    video = insert(:video_integration, user: ctx.user)
    told = %{"title" => "As told"}

    for {uid, attrs} <- [
          {"old-1", [last_notified_state: told, ical_sequence: 4]},
          {"old-2", [video_link: "https://video.example/1", video_integration_id: video.id]},
          {"new", []}
        ],
        do: integration |> cache(uid) |> Changeset.change(attrs) |> Repo.update!()

    claims = [claim("old-1", "new", nil), claim("old-2", "new", nil)]
    assert :ok = FormerUidQueries.unite(integration.id, claims)

    assert [row] = Repo.all(ProviderCalendarEventSchema)
    assert %{uid: "new", last_notified_state: ^told, ical_sequence: 4} = row
    assert row.video_link == "https://video.example/1"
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
